import Foundation
import Darwin

/// Everything 风格搜索语法解析与执行引擎。
/// 支持：
/// - 空格：AND（同时包含）
/// - `|`：OR（任一包含）
/// - `!`：NOT（排除）
/// - `*` / `?`：通配符（支持完整 UTF-8 字符）
/// - 双引号：短语匹配（如 `"my file"`）
/// - 区分大小写开关（Match Case）
/// - 正则表达式模式（Regex）
/// - 匹配路径开关（Match Path）
/// - 内置 8 大筛选器 + 用户自定义筛选器（扩展名 / 仅文件夹 / 附加查询语法）
///
/// 性能架构：
/// - 基于 `SearchArena` 连续 UTF-8 字节池（小写 + 原始大小写）+ SoA 元数据数组，扫描与排序全程零 ARC；
/// - `memchr` + 首尾字节预检 + `memcmp` SIMD 子串匹配；
/// - 迭代双指针 UTF-8 通配符匹配；
/// - `matchPath` 目录级预计算位表（O(D) 替代 O(N) 目录重复匹配）；
/// - `DispatchQueue.concurrentPerform` 多核无锁分片并发扫描。
public final class SearchEngine {
    public struct SearchQuery: Equatable {
        public let text: String
        public let matchPath: Bool
        public let matchCase: Bool
        public let useRegex: Bool
        public let category: FileCategory
        public let customFilter: CustomFilter?
        public let sortColumn: SortColumn
        public let sortAscending: Bool
        public let foldersFirst: Bool
        public let hideResultsWhenEmpty: Bool

        public init(
            text: String,
            matchPath: Bool,
            category: FileCategory,
            sortColumn: SortColumn,
            sortAscending: Bool,
            matchCase: Bool = false,
            useRegex: Bool = false,
            customFilter: CustomFilter? = nil,
            foldersFirst: Bool = true,
            hideResultsWhenEmpty: Bool = false
        ) {
            self.text = text
            self.matchPath = matchPath
            self.matchCase = matchCase
            self.useRegex = useRegex
            self.category = category
            self.customFilter = customFilter
            self.sortColumn = sortColumn
            self.sortAscending = sortAscending
            self.foldersFirst = foldersFirst
            self.hideResultsWhenEmpty = hideResultsWhenEmpty
        }
    }

    public struct SearchResult {
        public let matchedIndices: [Int]
        public let totalCount: Int
        public let elapsedMs: Double
        public let directories: [String]
        public let entries: [FileEntry]
        public let cancelled: Bool
        public let regexError: String?

        public init(
            matchedIndices: [Int],
            totalCount: Int,
            elapsedMs: Double,
            directories: [String],
            entries: [FileEntry],
            cancelled: Bool,
            regexError: String? = nil
        ) {
            self.matchedIndices = matchedIndices
            self.totalCount = totalCount
            self.elapsedMs = elapsedMs
            self.directories = directories
            self.entries = entries
            self.cancelled = cancelled
            self.regexError = regexError
        }
    }

    public init() {}

    private enum TermKind {
        case substring([UInt8], hasSlash: Bool)
        case wildcard([UInt8], hasSlash: Bool)
    }

    private struct Term {
        let isNegated: Bool
        let kind: TermKind
        /// 当 `matchPath == true` 且该词项不含 `/` 时，预先计算每个目录是否命中（长度为 dirCount）
        var dirHits: [UInt8] = []
    }

    /// 析取范式（DNF）：groups 之间为 OR，每个 group 内为 AND
    private struct CompiledQuery {
        var orGroups: [[Term]]

        var isEmpty: Bool {
            orGroups.isEmpty || orGroups.allSatisfy { $0.isEmpty }
        }
    }

    /// 执行搜索（可在后台线程调用，通过 `isCancelled` 快速中断过期搜索；可选上报实时进度与首批部分结果）
    public func execute(
        query: SearchQuery,
        index: FileIndex,
        isCancelled: () -> Bool,
        onProgress: ((Int, Int, Int) -> Void)? = nil,
        onPartialResult: ((SearchResult) -> Void)? = nil
    ) -> SearchResult {
        let start = CFAbsoluteTimeGetCurrent()
        let (directories, entries, arena) = index.snapshotWithArena()
        let totalEntries = entries.count

        if isCancelled() {
            return SearchResult(
                matchedIndices: [],
                totalCount: 0,
                elapsedMs: 0,
                directories: directories,
                entries: entries,
                cancelled: true
            )
        }

        let trimmedUserText = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let customFilter = query.customFilter
        let extraTrimmed = customFilter?.extraQuery.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // 空搜索框隐藏结果选项（仅当无搜索词、无分类筛选、无自定义筛选器时生效）
        if query.hideResultsWhenEmpty && trimmedUserText.isEmpty && query.category == .all && customFilter == nil {
            if let onProgress { onProgress(totalEntries, totalEntries, 0) }
            return SearchResult(
                matchedIndices: [],
                totalCount: 0,
                elapsedMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0,
                directories: directories,
                entries: entries,
                cancelled: false
            )
        }

        let customExtSet = customFilter.map { Set($0.extensions) } ?? []
        let categoryBit: UInt8 = (customFilter == nil) ? query.category.bitMask : 0

        // 正则表达式模式
        if query.useRegex && !trimmedUserText.isEmpty {
            let regexOptions: NSRegularExpression.Options = query.matchCase ? [] : [.caseInsensitive]
            let regex: NSRegularExpression
            do {
                regex = try NSRegularExpression(pattern: trimmedUserText, options: regexOptions)
            } catch {
                return SearchResult(
                    matchedIndices: [],
                    totalCount: 0,
                    elapsedMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0,
                    directories: directories,
                    entries: entries,
                    cancelled: false,
                    regexError: "正则表达式语法无效"
                )
            }

            // 如果自定义筛选器还附带了 extraQuery，作为附加 Everything 语法过滤
            var extraCompiled = compile(extraTrimmed, matchCase: query.matchCase)
            if query.matchPath && !extraCompiled.isEmpty {
                precomputeDirHits(compiled: &extraCompiled, arena: arena, matchCase: query.matchCase)
            }

            var matched = executeRegexScan(
                regex: regex,
                extraCompiled: extraCompiled,
                entries: entries,
                directories: directories,
                arena: arena,
                categoryBit: categoryBit,
                customFilter: customFilter,
                customExtSet: customExtSet,
                matchPath: query.matchPath,
                matchCase: query.matchCase,
                isCancelled: isCancelled
            )

            if isCancelled() {
                return SearchResult(
                    matchedIndices: [],
                    totalCount: 0,
                    elapsedMs: 0,
                    directories: directories,
                    entries: entries,
                    cancelled: true
                )
            }

            if let onProgress { onProgress(totalEntries, totalEntries, matched.count) }

            sortIndices(
                &matched,
                entries: entries,
                directories: directories,
                arena: arena,
                column: query.sortColumn,
                ascending: query.sortAscending,
                foldersFirst: query.foldersFirst
            )

            return SearchResult(
                matchedIndices: matched,
                totalCount: matched.count,
                elapsedMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0,
                directories: directories,
                entries: entries,
                cancelled: false
            )
        }

        // 标准 Everything 语法模式（支持合并自定义筛选器的 extraQuery）
        let combinedText: String
        if extraTrimmed.isEmpty {
            combinedText = trimmedUserText
        } else if trimmedUserText.isEmpty {
            combinedText = extraTrimmed
        } else {
            combinedText = "\(trimmedUserText) \(extraTrimmed)"
        }

        var compiled = compile(combinedText, matchCase: query.matchCase)
        let matchPath = query.matchPath
        let matchCase = query.matchCase

        // 当 matchPath 开启时，先对目录表做一次 O(D) 预匹配
        if matchPath && !compiled.isEmpty {
            precomputeDirHits(compiled: &compiled, arena: arena, matchCase: matchCase)
        }

        var matched: [Int] = []

        if compiled.isEmpty && categoryBit == 0 && customFilter == nil {
            matched = Array(0..<totalEntries)
            if let onProgress {
                onProgress(totalEntries, totalEntries, matched.count)
            }
        } else if totalEntries >= 16_384 {
            matched = parallelScan(
                compiled: compiled,
                entries: entries,
                arena: arena,
                totalEntries: totalEntries,
                categoryBit: categoryBit,
                customFilter: customFilter,
                customExtSet: customExtSet,
                matchPath: matchPath,
                matchCase: matchCase,
                isCancelled: isCancelled
            )
            if isCancelled() {
                return SearchResult(
                    matchedIndices: [],
                    totalCount: 0,
                    elapsedMs: 0,
                    directories: directories,
                    entries: entries,
                    cancelled: true
                )
            }
            if let onProgress {
                onProgress(totalEntries, totalEntries, matched.count)
            }
        } else {
            // 小规模索引单核顺序扫描
            matched.reserveCapacity(min(totalEntries, 2_048))
            var scratch: [UInt8] = []
            if matchPath { scratch.reserveCapacity(256) }
            var lastProgressTime = start
            var emittedPartial = false

            let nameBytesArr = matchCase ? arena.rawNameBytes : arena.nameBytes
            let nameOffsetsArr = matchCase ? arena.rawNameOffsets : arena.nameOffsets
            let dirBytesArr = matchCase ? arena.rawDirBytes : arena.dirBytes
            let dirOffsetsArr = matchCase ? arena.rawDirOffsets : arena.dirOffsets

            nameBytesArr.withUnsafeBufferPointer { nameBuf in
                nameOffsetsArr.withUnsafeBufferPointer { nameOff in
                    dirBytesArr.withUnsafeBufferPointer { dirBuf in
                        dirOffsetsArr.withUnsafeBufferPointer { dirOff in
                            arena.parentIndices.withUnsafeBufferPointer { parents in
                                arena.categoryMasks.withUnsafeBufferPointer { catMasks in
                                    for i in 0..<totalEntries {
                                        if (i & 0x3FFF) == 0 && isCancelled() { return }
                                        if (i & 0x7FFF) == 0 && i > 0 {
                                            let now = CFAbsoluteTimeGetCurrent()
                                            if let onProgress, (now - lastProgressTime) >= 0.1 {
                                                lastProgressTime = now
                                                onProgress(i, totalEntries, matched.count)
                                            }
                                            if !emittedPartial, let onPartialResult, matched.count >= 200, (now - start) >= 0.12 {
                                                emittedPartial = true
                                                onPartialResult(
                                                    SearchResult(
                                                        matchedIndices: matched,
                                                        totalCount: matched.count,
                                                        elapsedMs: (now - start) * 1000.0,
                                                        directories: directories,
                                                        entries: entries,
                                                        cancelled: false
                                                    )
                                                )
                                            }
                                        }
                                        if categoryBit != 0 && (catMasks[i] & categoryBit) == 0 {
                                            continue
                                        }
                                        if let cf = customFilter, !cf.matchesEntry(entries[i], extensionSet: customExtSet) {
                                            continue
                                        }
                                        if compiled.isEmpty {
                                            matched.append(i)
                                            continue
                                        }
                                        let nStart = Int(nameOff[i])
                                        let nLen = Int(nameOff[i + 1]) - nStart
                                        let nPtr = nameBuf.baseAddress!.advanced(by: nStart)

                                        let hit: Bool
                                        if matchPath {
                                            let pIdx = Int(parents[i])
                                            hit = Self.matchesCompiledPath(
                                                compiled,
                                                pIdx: pIdx,
                                                nPtr: nPtr,
                                                nLen: nLen,
                                                dirBuf: dirBuf,
                                                dirOff: dirOff,
                                                scratch: &scratch
                                            )
                                        } else {
                                            hit = Self.matchesCompiledName(compiled, nPtr: nPtr, nLen: nLen)
                                        }
                                        if hit {
                                            matched.append(i)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if isCancelled() {
                return SearchResult(
                    matchedIndices: [],
                    totalCount: 0,
                    elapsedMs: 0,
                    directories: directories,
                    entries: entries,
                    cancelled: true
                )
            }
            if let onProgress {
                onProgress(totalEntries, totalEntries, matched.count)
            }
        }

        sortIndices(
            &matched,
            entries: entries,
            directories: directories,
            arena: arena,
            column: query.sortColumn,
            ascending: query.sortAscending,
            foldersFirst: query.foldersFirst
        )

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return SearchResult(
            matchedIndices: matched,
            totalCount: matched.count,
            elapsedMs: elapsedMs,
            directories: directories,
            entries: entries,
            cancelled: false
        )
    }

    // MARK: - 多核正则并发扫描

    private func executeRegexScan(
        regex: NSRegularExpression,
        extraCompiled: CompiledQuery,
        entries: [FileEntry],
        directories: [String],
        arena: SearchArena,
        categoryBit: UInt8,
        customFilter: CustomFilter?,
        customExtSet: Set<String>,
        matchPath: Bool,
        matchCase: Bool,
        isCancelled: () -> Bool
    ) -> [Int] {
        let totalEntries = entries.count
        guard totalEntries > 0 else { return [] }

        let chunks = totalEntries >= 4_096 ? max(2, min(8, ProcessInfo.processInfo.activeProcessorCount)) : 1
        var shardResults = [[Int]](repeating: [], count: chunks)
        let chunkSize = (totalEntries + chunks - 1) / chunks

        let nameBytesArr = matchCase ? arena.rawNameBytes : arena.nameBytes
        let nameOffsetsArr = matchCase ? arena.rawNameOffsets : arena.nameOffsets
        let dirBytesArr = matchCase ? arena.rawDirBytes : arena.dirBytes
        let dirOffsetsArr = matchCase ? arena.rawDirOffsets : arena.dirOffsets

        nameBytesArr.withUnsafeBufferPointer { nameBuf in
            nameOffsetsArr.withUnsafeBufferPointer { nameOff in
                dirBytesArr.withUnsafeBufferPointer { dirBuf in
                    dirOffsetsArr.withUnsafeBufferPointer { dirOff in
                        arena.parentIndices.withUnsafeBufferPointer { parents in
                            arena.categoryMasks.withUnsafeBufferPointer { catMasks in
                                DispatchQueue.concurrentPerform(iterations: chunks) { shard in
                                    let lo = shard * chunkSize
                                    let hi = min(totalEntries, lo + chunkSize)
                                    guard lo < hi else { return }

                                    var local: [Int] = []
                                    local.reserveCapacity(128)
                                    var scratch: [UInt8] = []
                                    if matchPath && !extraCompiled.isEmpty { scratch.reserveCapacity(256) }

                                    for i in lo..<hi {
                                        if (i & 0xFFF) == 0 && isCancelled() { return }
                                        if categoryBit != 0 && (catMasks[i] & categoryBit) == 0 {
                                            continue
                                        }
                                        if let cf = customFilter, !cf.matchesEntry(entries[i], extensionSet: customExtSet) {
                                            continue
                                        }
                                        if !extraCompiled.isEmpty {
                                            let nStart = Int(nameOff[i])
                                            let nLen = Int(nameOff[i + 1]) - nStart
                                            let nPtr = nameBuf.baseAddress!.advanced(by: nStart)
                                            let extraHit: Bool
                                            if matchPath {
                                                extraHit = Self.matchesCompiledPath(
                                                    extraCompiled,
                                                    pIdx: Int(parents[i]),
                                                    nPtr: nPtr,
                                                    nLen: nLen,
                                                    dirBuf: dirBuf,
                                                    dirOff: dirOff,
                                                    scratch: &scratch
                                                )
                                            } else {
                                                extraHit = Self.matchesCompiledName(extraCompiled, nPtr: nPtr, nLen: nLen)
                                            }
                                            if !extraHit { continue }
                                        }

                                        let target = matchPath
                                            ? FileIndex.fullPath(for: entries[i], in: directories)
                                            : entries[i].name
                                        let range = NSRange(location: 0, length: target.utf16.count)
                                        if regex.firstMatch(in: target, options: [], range: range) != nil {
                                            local.append(i)
                                        }
                                    }
                                    shardResults[shard] = local
                                }
                            }
                        }
                    }
                }
            }
        }

        var totalMatched = 0
        for s in shardResults { totalMatched += s.count }
        var merged: [Int] = []
        merged.reserveCapacity(totalMatched)
        for s in shardResults { merged.append(contentsOf: s) }
        return merged
    }

    // MARK: - 多核无锁分片扫描

    private func parallelScan(
        compiled: CompiledQuery,
        entries: [FileEntry],
        arena: SearchArena,
        totalEntries: Int,
        categoryBit: UInt8,
        customFilter: CustomFilter?,
        customExtSet: Set<String>,
        matchPath: Bool,
        matchCase: Bool,
        isCancelled: () -> Bool
    ) -> [Int] {
        let chunks = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount))
        var shardResults = [[Int]](repeating: [], count: chunks)
        let chunkSize = (totalEntries + chunks - 1) / chunks

        let nameBytesArr = matchCase ? arena.rawNameBytes : arena.nameBytes
        let nameOffsetsArr = matchCase ? arena.rawNameOffsets : arena.nameOffsets
        let dirBytesArr = matchCase ? arena.rawDirBytes : arena.dirBytes
        let dirOffsetsArr = matchCase ? arena.rawDirOffsets : arena.dirOffsets

        nameBytesArr.withUnsafeBufferPointer { nameBuf in
            nameOffsetsArr.withUnsafeBufferPointer { nameOff in
                dirBytesArr.withUnsafeBufferPointer { dirBuf in
                    dirOffsetsArr.withUnsafeBufferPointer { dirOff in
                        arena.parentIndices.withUnsafeBufferPointer { parents in
                            arena.categoryMasks.withUnsafeBufferPointer { catMasks in
                                DispatchQueue.concurrentPerform(iterations: chunks) { shard in
                                    let lo = shard * chunkSize
                                    let hi = min(totalEntries, lo + chunkSize)
                                    guard lo < hi else { return }

                                    var local: [Int] = []
                                    local.reserveCapacity(256)
                                    var scratch: [UInt8] = []
                                    if matchPath { scratch.reserveCapacity(256) }

                                    for i in lo..<hi {
                                        if (i & 0x3FFF) == 0 && isCancelled() {
                                            return
                                        }
                                        if categoryBit != 0 && (catMasks[i] & categoryBit) == 0 {
                                            continue
                                        }
                                        if let cf = customFilter, !cf.matchesEntry(entries[i], extensionSet: customExtSet) {
                                            continue
                                        }
                                        if compiled.isEmpty {
                                            local.append(i)
                                            continue
                                        }
                                        let nStart = Int(nameOff[i])
                                        let nLen = Int(nameOff[i + 1]) - nStart
                                        let nPtr = nameBuf.baseAddress!.advanced(by: nStart)

                                        let hit: Bool
                                        if matchPath {
                                            let pIdx = Int(parents[i])
                                            hit = Self.matchesCompiledPath(
                                                compiled,
                                                pIdx: pIdx,
                                                nPtr: nPtr,
                                                nLen: nLen,
                                                dirBuf: dirBuf,
                                                dirOff: dirOff,
                                                scratch: &scratch
                                            )
                                        } else {
                                            hit = Self.matchesCompiledName(compiled, nPtr: nPtr, nLen: nLen)
                                        }
                                        if hit {
                                            local.append(i)
                                        }
                                    }
                                    shardResults[shard] = local
                                }
                            }
                        }
                    }
                }
            }
        }

        var totalMatched = 0
        for s in shardResults { totalMatched += s.count }
        var merged: [Int] = []
        merged.reserveCapacity(totalMatched)
        for s in shardResults { merged.append(contentsOf: s) }
        return merged
    }

    // MARK: - 目录级预匹配（matchPath 加速）

    private func precomputeDirHits(compiled: inout CompiledQuery, arena: SearchArena, matchCase: Bool) {
        let dirBytesArr = matchCase ? arena.rawDirBytes : arena.dirBytes
        let dirOffsetsArr = matchCase ? arena.rawDirOffsets : arena.dirOffsets
        let dirCount = max(0, dirOffsetsArr.count - 1)
        guard dirCount > 0 else { return }

        dirBytesArr.withUnsafeBufferPointer { dirBuf in
            dirOffsetsArr.withUnsafeBufferPointer { dirOff in
                guard let dirBase = dirBuf.baseAddress else { return }
                for gIdx in 0..<compiled.orGroups.count {
                    for tIdx in 0..<compiled.orGroups[gIdx].count {
                        let term = compiled.orGroups[gIdx][tIdx]
                        switch term.kind {
                        case .substring(let needle, let hasSlash) where !hasSlash:
                            var hits = [UInt8](repeating: 0, count: dirCount)
                            needle.withUnsafeBufferPointer { nBuf in
                                guard let nPtr = nBuf.baseAddress else { return }
                                let nLen = nBuf.count
                                for d in 0..<dirCount {
                                    let dStart = Int(dirOff[d])
                                    let dLen = Int(dirOff[d + 1]) - dStart
                                    if Self.containsBytes(hayPtr: dirBase.advanced(by: dStart), hayLen: dLen, needlePtr: nPtr, needleLen: nLen) {
                                        hits[d] = 1
                                    }
                                }
                            }
                            compiled.orGroups[gIdx][tIdx].dirHits = hits
                        default:
                            break
                        }
                    }
                }
            }
        }
    }

    // MARK: - 语法解析

    private func compile(_ rawQuery: String, matchCase: Bool) -> CompiledQuery {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return CompiledQuery(orGroups: [])
        }

        let groupStrings = splitOutsideQuotes(trimmed, separator: "|")
        var orGroups: [[Term]] = []

        for g in groupStrings {
            let tokens = tokenize(g)
            var terms: [Term] = []
            for token in tokens {
                var t = token
                var negated = false
                if t.hasPrefix("!") && t.count > 1 {
                    negated = true
                    t.removeFirst()
                }
                if t.hasPrefix("\"") && t.hasSuffix("\"") && t.count >= 2 {
                    t = String(t.dropFirst().dropLast())
                }
                guard !t.isEmpty else { continue }

                let normalized = matchCase ? t : t.lowercased()
                let bytes = Array(normalized.utf8)
                let hasSlash = bytes.contains(47) // '/'
                if bytes.contains(42) || bytes.contains(63) { // '*' or '?'
                    var pattern: [UInt8] = [42]
                    pattern.reserveCapacity(bytes.count + 2)
                    for b in bytes {
                        if b == 42 && pattern.last == 42 { continue }
                        pattern.append(b)
                    }
                    if pattern.last != 42 {
                        pattern.append(42)
                    }
                    terms.append(Term(isNegated: negated, kind: .wildcard(pattern, hasSlash: hasSlash)))
                } else {
                    terms.append(Term(isNegated: negated, kind: .substring(bytes, hasSlash: hasSlash)))
                }
            }
            if !terms.isEmpty {
                orGroups.append(terms)
            }
        }

        return CompiledQuery(orGroups: orGroups)
    }

    private func splitOutsideQuotes(_ text: String, separator: Character) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        for ch in text {
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
            } else if ch == separator && !inQuotes {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        parts.append(current)
        return parts
    }

    private func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        for ch in text {
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
            } else if ch.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    // MARK: - 零分配 SIMD / UTF-8 字节匹配

    @inline(__always)
    private static func containsBytes(
        hayPtr: UnsafePointer<UInt8>,
        hayLen: Int,
        needlePtr: UnsafePointer<UInt8>,
        needleLen: Int
    ) -> Bool {
        if needleLen == 0 { return true }
        if needleLen > hayLen { return false }

        let first = Int32(needlePtr[0])
        if needleLen == 1 {
            return memchr(hayPtr, first, hayLen) != nil
        }

        let lastIdx = needleLen - 1
        let lastByte = needlePtr[lastIdx]
        var remaining = hayLen - lastIdx
        var cursor = hayPtr

        while remaining > 0 {
            guard let foundRaw = memchr(cursor, first, remaining) else {
                return false
            }
            let found = UnsafePointer(foundRaw.assumingMemoryBound(to: UInt8.self))
            if found[lastIdx] == lastByte {
                if needleLen == 2 || memcmp(found.advanced(by: 1), needlePtr.advanced(by: 1), needleLen - 2) == 0 {
                    return true
                }
            }
            let step = cursor.distance(to: found) + 1
            cursor = found.advanced(by: 1)
            remaining -= step
        }
        return false
    }

    /// 迭代双指针 UTF-8 通配符匹配（`*` 匹配任意字节序列，`?` 匹配单个完整 UTF-8 字符）
    @inline(__always)
    private static func matchWildcardBytes(
        hayPtr: UnsafePointer<UInt8>,
        hayLen: Int,
        patPtr: UnsafePointer<UInt8>,
        patLen: Int
    ) -> Bool {
        var h = 0
        var p = 0
        var starP = -1
        var starH = 0

        while h < hayLen {
            if p < patLen {
                let pb = patPtr[p]
                if pb == 42 { // '*'
                    starP = p
                    p += 1
                    starH = h
                    continue
                }
                if pb == 63 { // '?' 跳过一个完整 UTF-8 字符
                    p += 1
                    let b = hayPtr[h]
                    if b < 0x80 {
                        h += 1
                    } else if (b & 0xE0) == 0xC0 {
                        h = min(hayLen, h + 2)
                    } else if (b & 0xF0) == 0xE0 {
                        h = min(hayLen, h + 3)
                    } else if (b & 0xF8) == 0xF0 {
                        h = min(hayLen, h + 4)
                    } else {
                        h += 1
                    }
                    continue
                }
                if pb == hayPtr[h] {
                    p += 1
                    h += 1
                    continue
                }
            }
            if starP != -1 {
                p = starP + 1
                starH += 1
                h = starH
                continue
            }
            return false
        }

        while p < patLen && patPtr[p] == 42 {
            p += 1
        }
        return p == patLen
    }

    @inline(__always)
    private static func matchTermBytes(
        _ term: Term,
        hayPtr: UnsafePointer<UInt8>,
        hayLen: Int
    ) -> Bool {
        switch term.kind {
        case .substring(let bytes, _):
            return bytes.withUnsafeBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return true }
                return containsBytes(hayPtr: hayPtr, hayLen: hayLen, needlePtr: ptr, needleLen: buf.count)
            }
        case .wildcard(let pattern, _):
            return pattern.withUnsafeBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return true }
                return matchWildcardBytes(hayPtr: hayPtr, hayLen: hayLen, patPtr: ptr, patLen: buf.count)
            }
        }
    }

    @inline(__always)
    private static func matchesCompiledName(
        _ query: CompiledQuery,
        nPtr: UnsafePointer<UInt8>,
        nLen: Int
    ) -> Bool {
        for andGroup in query.orGroups {
            var groupMatched = true
            for term in andGroup {
                let hit = matchTermBytes(term, hayPtr: nPtr, hayLen: nLen)
                if term.isNegated ? hit : !hit {
                    groupMatched = false
                    break
                }
            }
            if groupMatched {
                return true
            }
        }
        return false
    }

    @inline(__always)
    private static func buildFullPathBytes(
        pIdx: Int,
        nPtr: UnsafePointer<UInt8>,
        nLen: Int,
        dirBuf: UnsafeBufferPointer<UInt8>,
        dirOff: UnsafeBufferPointer<UInt32>,
        scratch: inout [UInt8]
    ) {
        scratch.removeAll(keepingCapacity: true)
        if pIdx >= 0 && pIdx + 1 < dirOff.count, let dirBase = dirBuf.baseAddress {
            let dStart = Int(dirOff[pIdx])
            let dLen = Int(dirOff[pIdx + 1]) - dStart
            if dLen > 0 {
                scratch.append(contentsOf: UnsafeBufferPointer(start: dirBase.advanced(by: dStart), count: dLen))
                if !(dLen == 1 && dirBase[dStart] == 47) {
                    scratch.append(47) // '/'
                }
            }
        }
        scratch.append(contentsOf: UnsafeBufferPointer(start: nPtr, count: nLen))
    }

    @inline(__always)
    private static func matchesCompiledPath(
        _ query: CompiledQuery,
        pIdx: Int,
        nPtr: UnsafePointer<UInt8>,
        nLen: Int,
        dirBuf: UnsafeBufferPointer<UInt8>,
        dirOff: UnsafeBufferPointer<UInt32>,
        scratch: inout [UInt8]
    ) -> Bool {
        var builtFull = false
        for andGroup in query.orGroups {
            var groupMatched = true
            for term in andGroup {
                let hit: Bool
                switch term.kind {
                case .substring(_, let hasSlash) where !hasSlash:
                    if pIdx >= 0 && pIdx < term.dirHits.count && term.dirHits[pIdx] != 0 {
                        hit = true
                    } else {
                        hit = matchTermBytes(term, hayPtr: nPtr, hayLen: nLen)
                    }
                default:
                    if !builtFull {
                        buildFullPathBytes(pIdx: pIdx, nPtr: nPtr, nLen: nLen, dirBuf: dirBuf, dirOff: dirOff, scratch: &scratch)
                        builtFull = true
                    }
                    hit = scratch.withUnsafeBufferPointer { sBuf in
                        guard let sPtr = sBuf.baseAddress else { return false }
                        return matchTermBytes(term, hayPtr: sPtr, hayLen: sBuf.count)
                    }
                }
                if term.isNegated ? hit : !hit {
                    groupMatched = false
                    break
                }
            }
            if groupMatched {
                return true
            }
        }
        return false
    }

    // MARK: - SoA 零 ARC 排序

    @inline(__always)
    private static func compareSlice(
        base: UnsafePointer<UInt8>,
        offsets: UnsafeBufferPointer<UInt32>,
        _ a: Int,
        _ b: Int
    ) -> Int32 {
        let aStart = Int(offsets[a])
        let aLen = Int(offsets[a + 1]) - aStart
        let bStart = Int(offsets[b])
        let bLen = Int(offsets[b + 1]) - bStart
        let minLen = min(aLen, bLen)
        if minLen > 0 {
            let cmp = memcmp(base.advanced(by: aStart), base.advanced(by: bStart), minLen)
            if cmp != 0 { return cmp }
        }
        if aLen == bLen { return 0 }
        return aLen < bLen ? -1 : 1
    }

    private func sortIndices(
        _ indices: inout [Int],
        entries: [FileEntry],
        directories: [String],
        arena: SearchArena,
        column: SortColumn,
        ascending: Bool,
        foldersFirst: Bool
    ) {
        guard indices.count > 1 else { return }

        if indices.count <= 1_000 {
            indices.sort { a, b in
                let ea = entries[a]
                let eb = entries[b]

                if foldersFirst && column != .size && ea.isDirectory != eb.isDirectory {
                    return ea.isDirectory
                }

                let comparison: ComparisonResult
                switch column {
                case .name:
                    comparison = ea.name.localizedStandardCompare(eb.name)
                case .path:
                    let pa = FileIndex.directoryPath(for: ea, in: directories)
                    let pb = FileIndex.directoryPath(for: eb, in: directories)
                    comparison = pa.localizedStandardCompare(pb)
                    if comparison == .orderedSame {
                        let nc = ea.name.localizedStandardCompare(eb.name)
                        return ascending ? (nc == .orderedAscending) : (nc == .orderedDescending)
                    }
                case .size:
                    if ea.size == eb.size {
                        let nc = ea.name.localizedStandardCompare(eb.name)
                        return ascending ? (nc == .orderedAscending) : (nc == .orderedDescending)
                    }
                    comparison = ea.size < eb.size ? .orderedAscending : .orderedDescending
                case .type:
                    let ta = ea.isDirectory ? "" : ea.fileExtensionLowercased
                    let tb = eb.isDirectory ? "" : eb.fileExtensionLowercased
                    comparison = ta.localizedStandardCompare(tb)
                    if comparison == .orderedSame {
                        let nc = ea.name.localizedStandardCompare(eb.name)
                        return ascending ? (nc == .orderedAscending) : (nc == .orderedDescending)
                    }
                case .mtime:
                    if ea.mtime == eb.mtime {
                        let nc = ea.name.localizedStandardCompare(eb.name)
                        return ascending ? (nc == .orderedAscending) : (nc == .orderedDescending)
                    }
                    comparison = ea.mtime < eb.mtime ? .orderedAscending : .orderedDescending
                case .ctime:
                    if ea.ctime == eb.ctime {
                        let nc = ea.name.localizedStandardCompare(eb.name)
                        return ascending ? (nc == .orderedAscending) : (nc == .orderedDescending)
                    }
                    comparison = ea.ctime < eb.ctime ? .orderedAscending : .orderedDescending
                }

                return ascending ? (comparison == .orderedAscending) : (comparison == .orderedDescending)
            }
            return
        }

        arena.nameBytes.withUnsafeBufferPointer { nameBuf in
            arena.nameOffsets.withUnsafeBufferPointer { nameOff in
                arena.dirBytes.withUnsafeBufferPointer { dirBuf in
                    arena.dirOffsets.withUnsafeBufferPointer { dirOff in
                        arena.parentIndices.withUnsafeBufferPointer { parents in
                            arena.sizes.withUnsafeBufferPointer { sizes in
                                arena.mtimes.withUnsafeBufferPointer { mtimes in
                                    arena.ctimes.withUnsafeBufferPointer { ctimes in
                                        arena.isDirectories.withUnsafeBufferPointer { isDirs in
                                            guard let nameBase = nameBuf.baseAddress else { return }
                                            let dirBase = dirBuf.baseAddress

                                            indices.sort { a, b in
                                                if foldersFirst && column != .size && isDirs[a] != isDirs[b] {
                                                    return isDirs[a] != 0
                                                }

                                                switch column {
                                                case .name:
                                                    let c = Self.compareSlice(base: nameBase, offsets: nameOff, a, b)
                                                    return ascending ? (c < 0) : (c > 0)
                                                case .path:
                                                    if let dirBase {
                                                        let pa = Int(parents[a])
                                                        let pb = Int(parents[b])
                                                        if pa != pb && pa >= 0 && pb >= 0 && pa + 1 < dirOff.count && pb + 1 < dirOff.count {
                                                            let c = Self.compareSlice(base: dirBase, offsets: dirOff, pa, pb)
                                                            if c != 0 {
                                                                return ascending ? (c < 0) : (c > 0)
                                                            }
                                                        }
                                                    }
                                                    let nc = Self.compareSlice(base: nameBase, offsets: nameOff, a, b)
                                                    return ascending ? (nc < 0) : (nc > 0)
                                                case .size:
                                                    let sa = sizes[a]
                                                    let sb = sizes[b]
                                                    if sa != sb {
                                                        return ascending ? (sa < sb) : (sa > sb)
                                                    }
                                                    let nc = Self.compareSlice(base: nameBase, offsets: nameOff, a, b)
                                                    return ascending ? (nc < 0) : (nc > 0)
                                                case .type:
                                                    let ta = isDirs[a] != 0 ? "" : entries[a].fileExtensionLowercased
                                                    let tb = isDirs[b] != 0 ? "" : entries[b].fileExtensionLowercased
                                                    if ta != tb {
                                                        return ascending ? (ta < tb) : (ta > tb)
                                                    }
                                                    let nc = Self.compareSlice(base: nameBase, offsets: nameOff, a, b)
                                                    return ascending ? (nc < 0) : (nc > 0)
                                                case .mtime:
                                                    let ma = mtimes[a]
                                                    let mb = mtimes[b]
                                                    if ma != mb {
                                                        return ascending ? (ma < mb) : (ma > mb)
                                                    }
                                                    let nc = Self.compareSlice(base: nameBase, offsets: nameOff, a, b)
                                                    return ascending ? (nc < 0) : (nc > 0)
                                                case .ctime:
                                                    let ca = ctimes[a]
                                                    let cb = ctimes[b]
                                                    if ca != cb {
                                                        return ascending ? (ca < cb) : (ca > cb)
                                                    }
                                                    let nc = Self.compareSlice(base: nameBase, offsets: nameOff, a, b)
                                                    return ascending ? (nc < 0) : (nc > 0)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
