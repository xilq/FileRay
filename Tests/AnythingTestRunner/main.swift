import Foundation
import Darwin
import AnythingCore

// MARK: - 轻量级零依赖断言测试框架（兼容仅安装 Command Line Tools 的 CI/本地环境）

private var totalTests = 0
private var failedTests = 0
private var failureMessages: [String] = []

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #fileID, line: Int = #line) {
    if !condition() {
        failureMessages.append("[\(file):\(line)] \(message)")
        failedTests += 1
    }
}

private func runTest(_ name: String, _ block: () throws -> Void) {
    totalTests += 1
    let before = failedTests
    do {
        try block()
    } catch {
        failureMessages.append("[\(name)] Threw error: \(error)")
        failedTests += 1
    }
    if failedTests == before {
        print("PASS  \(name)")
    } else {
        print("FAIL  \(name)")
    }
}

// MARK: - 单元测试与集成测试

func runAllTests() {
    runTest("FileEntry.fileExtensionEdgeCases") {
        let normal = FileEntry(name: "Report.PDF", parentIndex: 0, size: 100, mtime: 1, ctime: 1, flags: [])
        expect(normal.fileExtensionLowercased == "pdf", "PDF 应小写化为 pdf")

        let multiDot = FileEntry(name: "archive.tar.gz", parentIndex: 0, size: 100, mtime: 1, ctime: 1, flags: [])
        expect(multiDot.fileExtensionLowercased == "gz", "多点文件名应取最后一个扩展名 gz")

        let dotfile = FileEntry(name: ".gitignore", parentIndex: 0, size: 10, mtime: 1, ctime: 1, flags: [.isHidden])
        expect(dotfile.fileExtensionLowercased == "", "点文件不应有扩展名")

        let noExt = FileEntry(name: "Makefile", parentIndex: 0, size: 20, mtime: 1, ctime: 1, flags: [])
        expect(noExt.fileExtensionLowercased == "", "无扩展名文件应返回空串")

        let dirWithDot = FileEntry(name: "MyApp.app", parentIndex: 0, size: 0, mtime: 1, ctime: 1, flags: [.isDirectory, .isAppBundle])
        expect(dirWithDot.fileExtensionLowercased == "", "目录不应返回扩展名")
    }

    runTest("FileCategory.matchesAllEightCategories") {
        let folder = FileEntry(name: "Docs", parentIndex: 0, size: 0, mtime: 0, ctime: 0, flags: [.isDirectory])
        let img = FileEntry(name: "photo.HEIC", parentIndex: 0, size: 1, mtime: 0, ctime: 0, flags: [])
        let vid = FileEntry(name: "clip.mp4", parentIndex: 0, size: 1, mtime: 0, ctime: 0, flags: [])
        let aud = FileEntry(name: "song.flac", parentIndex: 0, size: 1, mtime: 0, ctime: 0, flags: [])
        let doc = FileEntry(name: "notes.md", parentIndex: 0, size: 1, mtime: 0, ctime: 0, flags: [])
        let zip = FileEntry(name: "bundle.tar.gz", parentIndex: 0, size: 1, mtime: 0, ctime: 0, flags: [])
        let app = FileEntry(name: "Safari.app", parentIndex: 0, size: 0, mtime: 0, ctime: 0, flags: [.isDirectory, .isAppBundle])
        let bin = FileEntry(name: "tool", parentIndex: 0, size: 1, mtime: 0, ctime: 0, flags: [.isExecutable])

        expect(FileCategory.all.matches(folder), "all 匹配文件夹")
        expect(FileCategory.all.matches(img), "all 匹配图片")
        expect(FileCategory.folder.matches(folder), "folder 匹配目录")
        expect(!FileCategory.folder.matches(doc), "folder 不匹配文件")
        expect(FileCategory.image.matches(img), "image 匹配 HEIC")
        expect(!FileCategory.image.matches(folder), "image 不匹配目录")
        expect(FileCategory.video.matches(vid), "video 匹配 mp4")
        expect(FileCategory.audio.matches(aud), "audio 匹配 flac")
        expect(FileCategory.document.matches(doc), "document 匹配 md")
        expect(FileCategory.archive.matches(zip), "archive 匹配 gz")
        expect(FileCategory.executable.matches(app), "executable 匹配 app")
        expect(FileCategory.executable.matches(bin), "executable 匹配可执行标志")
    }

    runTest("AppSettings.normalizePaths") {
        let out = AppSettings.normalizePaths([
            "  /tmp/foo/  ",
            "/tmp/foo",
            "/",
            "///",
            "",
            "   "
        ])
        expect(out == ["/tmp/foo", "/"], "应去重、去空白并保留根目录，实际: \(out)")
    }

    runTest("FileIndex.snapshotRoundTripAndUnicode") {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnythingTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let snapURL = tempDir.appendingPathComponent("index.bin")

        let index = FileIndex()
        index.replaceAll(
            directories: ["/", "/Users/test"],
            entries: [
                FileEntry(name: "Users", parentIndex: 0, size: 0, mtime: 100, ctime: 90, flags: [.isDirectory]),
                FileEntry(name: "中文文件.txt", parentIndex: 1, size: 2048, mtime: 200, ctime: 150, flags: [.isHidden])
            ],
            date: Date(timeIntervalSince1970: 1700000000)
        )
        try index.saveSnapshot(to: snapURL)

        let loaded = FileIndex()
        expect(loaded.loadSnapshot(from: snapURL), "合法快照应加载成功")
        expect(loaded.directoryCount == 2, "目录数应为 2")
        expect(loaded.count == 2, "条目数应为 2")
        let snap = loaded.snapshot()
        expect(FileIndex.fullPath(for: snap.entries[1], in: snap.directories) == "/Users/test/中文文件.txt", "Unicode 路径应往返一致")
        expect(snap.entries[1].size == 2048, "文件大小应一致")
        expect(snap.entries[1].isHidden, "隐藏标记应一致")
    }

    runTest("FileIndex.snapshotRejectsCorruptedAndForgedData") {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnythingCorrupt_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let index = FileIndex()

        let shortURL = tempDir.appendingPathComponent("short.bin")
        try Data([0x01, 0x02, 0x03]).write(to: shortURL)
        expect(!index.loadSnapshot(from: shortURL), "截断快照应被拒绝")

        let badMagicURL = tempDir.appendingPathComponent("badmagic.bin")
        var badMagic = Data(count: 24)
        badMagic[0] = 0xFF
        try badMagic.write(to: badMagicURL)
        expect(!index.loadSnapshot(from: badMagicURL), "错误魔数应被拒绝")

        let forgedURL = tempDir.appendingPathComponent("forged.bin")
        var forged = Data()
        func appendU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { forged.append(contentsOf: $0) } }
        func appendI64(_ v: Int64) { var le = v.littleEndian; withUnsafeBytes(of: &le) { forged.append(contentsOf: $0) } }
        appendU32(0x414E5954); appendU32(1); appendI64(1700000000); appendU32(1); appendU32(50_000_000)
        try forged.write(to: forgedURL)
        expect(!index.loadSnapshot(from: forgedURL), "伪造巨额 entryCount 快照应被拒绝（防 OOM）")

        let badParentURL = tempDir.appendingPathComponent("badparent.bin")
        var bp = Data()
        func addU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { bp.append(contentsOf: $0) } }
        func addI32(_ v: Int32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { bp.append(contentsOf: $0) } }
        func addI64(_ v: Int64) { var le = v.littleEndian; withUnsafeBytes(of: &le) { bp.append(contentsOf: $0) } }
        addU32(0x414E5954); addU32(1); addI64(1700000000); addU32(1); addU32(1)
        addU32(1); bp.append(contentsOf: "/".utf8)
        addI32(99); addI64(10); addI64(1); addI64(1); bp.append(0)
        addU32(1); bp.append(contentsOf: "a".utf8)
        try bp.write(to: badParentURL)
        expect(!index.loadSnapshot(from: badParentURL), "越界 parentIndex 快照应被拒绝")
    }

    runTest("FileIndex.batchUpdateAndRemove") {
        let index = FileIndex()
        index.replaceAll(
            directories: ["/a", "/a/sub", "/b"],
            entries: [
                FileEntry(name: "old_a.txt", parentIndex: 0, size: 1, mtime: 1, ctime: 1, flags: []),
                FileEntry(name: "sub_file.txt", parentIndex: 1, size: 2, mtime: 1, ctime: 1, flags: []),
                FileEntry(name: "keep_b.txt", parentIndex: 2, size: 3, mtime: 1, ctime: 1, flags: [])
            ]
        )

        index.batchUpdateDirectories([
            "/a": [FileEntry(name: "new_a.txt", parentIndex: -1, size: 10, mtime: 2, ctime: 2, flags: [])],
            "/c": [FileEntry(name: "new_c.txt", parentIndex: -1, size: 20, mtime: 2, ctime: 2, flags: [])]
        ])

        let snap1 = index.snapshot()
        let paths1 = Set(snap1.entries.map { FileIndex.fullPath(for: $0, in: snap1.directories) })
        expect(paths1 == Set(["/a/new_a.txt", "/a/sub/sub_file.txt", "/b/keep_b.txt", "/c/new_c.txt"]), "batchUpdate 结果不符")

        index.removePath("/a")
        let snap2 = index.snapshot()
        let paths2 = Set(snap2.entries.map { FileIndex.fullPath(for: $0, in: snap2.directories) })
        expect(paths2 == Set(["/b/keep_b.txt", "/c/new_c.txt"]), "递归 removePath 结果不符")
    }

    runTest("FastScanner.optionsSymlinkLoopAndAccuracy") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnythingScan_\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("excluded"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("Demo.app/Contents"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        try Data("hello".utf8).write(to: root.appendingPathComponent("docs/readme.md"))
        try Data("secret".utf8).write(to: root.appendingPathComponent(".hidden"))
        try Data("skip".utf8).write(to: root.appendingPathComponent("excluded/ignored.txt"))
        try Data("inside".utf8).write(to: root.appendingPathComponent("Demo.app/Contents/Info.plist"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("loop_link"), withDestinationURL: root)

        let scanner = FastScanner()

        let r1 = scanner.scan(options: .init(
            includePaths: [root.path],
            excludePaths: [root.appendingPathComponent("excluded").path],
            indexAppBundleContents: false,
            indexHiddenFiles: false
        ))
        let n1 = Set(r1.entries.map(\.name))
        expect(!r1.cancelled, "默认扫描不应取消")
        expect(n1.contains("readme.md"), "应包含 readme.md")
        expect(n1.contains("Demo.app"), "应包含 Demo.app")
        expect(n1.contains("loop_link"), "应包含软链条目")
        expect(!n1.contains(".hidden"), "关闭隐藏文件时不应包含 .hidden")
        expect(!n1.contains("ignored.txt"), "应排除 excluded 目录")
        expect(!n1.contains("Info.plist"), "关闭 .app 内部时不应包含 Info.plist")

        let r2 = scanner.scan(options: .init(
            includePaths: [root.path],
            excludePaths: [root.appendingPathComponent("excluded").path],
            indexAppBundleContents: true,
            indexHiddenFiles: true
        ))
        let n2 = Set(r2.entries.map(\.name))
        expect(n2.contains(".hidden"), "开启隐藏文件应包含 .hidden")
        expect(n2.contains("Info.plist"), "开启 .app 内部应包含 Info.plist")
        expect(!n2.contains("ignored.txt"), "仍应排除 excluded 目录")

        if let readme = r1.entries.first(where: { $0.name == "readme.md" }) {
            expect(readme.size == 5 && !readme.isDirectory && readme.mtime > 0 && readme.ctime > 0, "readme.md 属性应准确")
        } else {
            expect(false, "未找到 readme.md")
        }

        let cancelled = scanner.scan(
            options: .init(includePaths: [root.path], excludePaths: [], indexAppBundleContents: false, indexHiddenFiles: false),
            isCancelled: { true }
        )
        expect(cancelled.cancelled, "取消标志应生效")
    }

    runTest("SearchEngine.syntaxAndSortingAndCancel") {
        let index = FileIndex()
        index.replaceAll(
            directories: ["/Users/test/docs", "/Users/test/images", "/Users/test/code"],
            entries: [
                FileEntry(name: "Report_2026.pdf", parentIndex: 0, size: 500, mtime: 300, ctime: 100, flags: []),
                FileEntry(name: "Report_Draft.txt", parentIndex: 0, size: 100, mtime: 300, ctime: 100, flags: []),
                FileEntry(name: "vacation.png", parentIndex: 1, size: 900, mtime: 100, ctime: 50, flags: []),
                FileEntry(name: "app(v2)+[final].swift", parentIndex: 2, size: 300, mtime: 200, ctime: 150, flags: []),
                FileEntry(name: "My Notes.md", parentIndex: 0, size: 200, mtime: 400, ctime: 200, flags: []),
                FileEntry(name: "Archive", parentIndex: 0, size: 0, mtime: 500, ctime: 300, flags: [.isDirectory])
            ]
        )
        let engine = SearchEngine()
        func run(_ text: String, matchPath: Bool = false, category: FileCategory = .all) -> [String] {
            let res = engine.execute(
                query: .init(text: text, matchPath: matchPath, category: category, sortColumn: .name, sortAscending: true),
                index: index,
                isCancelled: { false }
            )
            return res.matchedIndices.map { res.entries[$0].name }
        }

        expect(run("report pdf") == ["Report_2026.pdf"], "AND 语法失败")
        expect(Set(run("vacation | notes")) == Set(["vacation.png", "My Notes.md"]), "OR 语法失败")
        expect(run("report !draft") == ["Report_2026.pdf"], "NOT 语法失败")
        expect(run("report*.pdf") == ["Report_2026.pdf"], "* 通配符失败")
        expect(run("report_202?.pdf") == ["Report_2026.pdf"], "? 通配符失败")
        expect(run("app(v2)+[final].swift") == ["app(v2)+[final].swift"], "正则元字符转义失败")
        expect(run("\"my notes\"") == ["My Notes.md"], "引号短语失败")
        expect(run("images vacation", matchPath: false).isEmpty, "关闭 MatchPath 不应匹配目录名")
        expect(run("images vacation", matchPath: true) == ["vacation.png"], "开启 MatchPath 应匹配目录名")
        expect(run("", category: .folder) == ["Archive"], "folder 筛选失败")
        expect(run("", category: .image) == ["vacation.png"], "image 筛选失败")

        let bySizeDesc = engine.execute(
            query: .init(text: "", matchPath: false, category: .all, sortColumn: .size, sortAscending: false),
            index: index,
            isCancelled: { false }
        )
        expect(bySizeDesc.entries[bySizeDesc.matchedIndices.first!].name == "vacation.png", "大小降序首项错误")
        expect(bySizeDesc.entries[bySizeDesc.matchedIndices.last!].name == "Archive", "大小降序末项错误")

        let byMtimeAsc = engine.execute(
            query: .init(text: "report", matchPath: false, category: .all, sortColumn: .mtime, sortAscending: true),
            index: index,
            isCancelled: { false }
        )
        expect(byMtimeAsc.matchedIndices.map { byMtimeAsc.entries[$0].name } == ["Report_2026.pdf", "Report_Draft.txt"], "mtime 等值 tie-breaker 不稳定")

        let cancelled = engine.execute(
            query: .init(text: "report", matchPath: false, category: .all, sortColumn: .name, sortAscending: true),
            index: index,
            isCancelled: { true }
        )
        expect(cancelled.cancelled && cancelled.matchedIndices.isEmpty, "搜索取消应立即返回空")
    }

    runTest("FSEvents.exclusionAndNoOpBatchUpdateDoesNotBumpVersion") {
        let scanner = FastScanner()
        let opts = FastScanner.ScanOptions(
            includePaths: ["/"],
            excludePaths: ["/System", "/Library/Caches", "/private/var/vm"],
            indexAppBundleContents: false,
            indexHiddenFiles: false
        )
        expect(scanner.isPathExcluded("/System/Library/Logs", options: opts), "应拦截 excludePaths 子目录")
        expect(scanner.isPathExcluded("/Library/Caches", options: opts), "应拦截 excludePaths 本身")
        expect(scanner.isPathExcluded("/Applications/Xcode.app/Contents/MacOS", options: opts), "应拦截 .app 包内部目录")
        expect(scanner.isPathExcluded("/Users/test/.cache/foo", options: opts), "关闭隐藏文件时应拦截隐藏目录")
        expect(!scanner.isPathExcluded("/Users/test/Documents", options: opts), "正常目录不应被排除")

        let idx = FileIndex()
        let entry = FileEntry(name: "a.txt", parentIndex: 0, size: 42, mtime: 100, ctime: 90, flags: [])
        idx.replaceAll(directories: ["/tmp/dir"], entries: [entry])
        let v1 = idx.version

        // 写入相同内容不应判定为变更，也不递增 version
        let sameChanged = idx.batchUpdateDirectories(["/tmp/dir": [entry]])
        expect(!sameChanged, "完全相同的目录快照不应触发变更")
        expect(idx.version == v1, "无变更时 version 不应递增")

        // 对未索引目录写入空数组也不应触发变更
        let emptyNewChanged = idx.batchUpdateDirectories(["/tmp/not_indexed": []])
        expect(!emptyNewChanged, "未索引目录的空更新不应触发变更")
        expect(idx.version == v1, "未索引空更新时 version 不应递增")

        // 真正修改条目时应返回 true 且递增 version
        let updatedEntry = FileEntry(name: "b.txt", parentIndex: 0, size: 99, mtime: 200, ctime: 90, flags: [])
        let realChanged = idx.batchUpdateDirectories(["/tmp/dir": [updatedEntry]])
        expect(realChanged, "条目实质变更应返回 true")
        expect(idx.version == v1 + 1, "条目实质变更应递增 version")
    }

    runTest("SearchEngine.matchCaseAndRegexAndCustomFilter") {
        let index = FileIndex()
        index.replaceAll(
            directories: ["/Users/test/Src", "/Users/test/src"],
            entries: [
                FileEntry(name: "Readme.md", parentIndex: 0, size: 100, mtime: 1, ctime: 1, flags: []),
                FileEntry(name: "readme.md", parentIndex: 1, size: 100, mtime: 1, ctime: 1, flags: []),
                FileEntry(name: "Main_2026.swift", parentIndex: 0, size: 200, mtime: 1, ctime: 1, flags: []),
                FileEntry(name: "Test_2026.swift", parentIndex: 0, size: 200, mtime: 1, ctime: 1, flags: []),
                FileEntry(name: "ZFolder", parentIndex: 0, size: 0, mtime: 1, ctime: 1, flags: [.isDirectory])
            ]
        )
        let engine = SearchEngine()

        // 区分大小写
        let caseRes = engine.execute(
            query: .init(text: "Readme", matchPath: false, category: .all, sortColumn: .name, sortAscending: true, matchCase: true),
            index: index,
            isCancelled: { false }
        )
        expect(caseRes.matchedIndices.map { caseRes.entries[$0].name } == ["Readme.md"], "区分大小写应仅命中 Readme.md")

        // 合法正则 + 区分大小写
        let regexRes = engine.execute(
            query: .init(text: "^Main_\\d{4}\\.swift$", matchPath: false, category: .all, sortColumn: .name, sortAscending: true, matchCase: true, useRegex: true),
            index: index,
            isCancelled: { false }
        )
        expect(regexRes.regexError == nil, "合法正则不应报错")
        expect(regexRes.matchedIndices.map { regexRes.entries[$0].name } == ["Main_2026.swift"], "正则应精确命中 Main_2026.swift")

        // 非法正则安全降级
        let badRegex = engine.execute(
            query: .init(text: "[unclosed", matchPath: false, category: .all, sortColumn: .name, sortAscending: true, useRegex: true),
            index: index,
            isCancelled: { false }
        )
        expect(badRegex.regexError != nil && badRegex.matchedIndices.isEmpty, "非法正则应返回错误提示且不崩溃")

        // 自定义筛选器（扩展名 + 附加查询语法 !Test）
        let swiftFilter = CustomFilter(name: "仅源码", extensions: [".swift"], extraQuery: "!Test")
        let cfRes = engine.execute(
            query: .init(text: "", matchPath: false, category: .all, sortColumn: .name, sortAscending: true, customFilter: swiftFilter),
            index: index,
            isCancelled: { false }
        )
        expect(cfRes.matchedIndices.map { cfRes.entries[$0].name } == ["Main_2026.swift"], "自定义筛选器应过滤扩展名并应用附加语法")

        // foldersFirst = false 时，ZFolder 按名称应排在最后
        let noFoldersFirst = engine.execute(
            query: .init(text: "", matchPath: false, category: .all, sortColumn: .name, sortAscending: true, foldersFirst: false),
            index: index,
            isCancelled: { false }
        )
        expect(noFoldersFirst.entries[noFoldersFirst.matchedIndices.last!].name == "ZFolder", "关闭文件夹置顶时 ZFolder 应在末尾")

        // hideResultsWhenEmpty = true
        let hiddenEmpty = engine.execute(
            query: .init(text: "", matchPath: false, category: .all, sortColumn: .name, sortAscending: true, hideResultsWhenEmpty: true),
            index: index,
            isCancelled: { false }
        )
        expect(hiddenEmpty.matchedIndices.isEmpty, "开启空搜索隐藏结果时应返回空")
    }

    runTest("FileIndex.releaseSearchArenaRebuildsCleanly") {
        let index = FileIndex()
        index.replaceAll(
            directories: ["/tmp"],
            entries: [FileEntry(name: "Alpha.txt", parentIndex: 0, size: 10, mtime: 1, ctime: 1, flags: [])]
        )
        let engine = SearchEngine()
        let before = engine.execute(
            query: .init(text: "Alpha", matchPath: false, category: .all, sortColumn: .name, sortAscending: true, matchCase: true),
            index: index,
            isCancelled: { false }
        )
        expect(before.matchedIndices.count == 1, "释放前应命中")

        index.releaseSearchArena()
        let after = engine.execute(
            query: .init(text: "Alpha", matchPath: false, category: .all, sortColumn: .name, sortAscending: true, matchCase: true),
            index: index,
            isCancelled: { false }
        )
        expect(after.matchedIndices.count == 1, "闲时释放 SearchArena 后再次查询应自动重建并命中")
    }

    runTest("FastScanner.excludedExtensions") {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnythingExtExcl_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("keep".utf8).write(to: root.appendingPathComponent("note.md"))
        try Data("skip".utf8).write(to: root.appendingPathComponent("cache.tmp"))

        let scanner = FastScanner()
        let r = scanner.scan(options: .init(
            includePaths: [root.path],
            excludePaths: [],
            indexAppBundleContents: false,
            indexHiddenFiles: false,
            excludedExtensions: [".tmp"]
        ))
        let names = Set(r.entries.map(\.name))
        expect(names.contains("note.md") && !names.contains("cache.tmp"), "excludedExtensions 应跳过 .tmp 文件")
    }

    runTest("FileIndex.snapshotAndIncrementalSync") {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnythingSnap_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let snapURL = tempDir.appendingPathComponent("index.bin")

        let opts1 = FastScanner.ScanOptions(
            includePaths: ["/Users/test"],
            excludePaths: ["/System"],
            indexAppBundleContents: false,
            indexHiddenFiles: false
        )
        let opts2 = FastScanner.ScanOptions(
            includePaths: ["/Users/test"],
            excludePaths: ["/System"],
            indexAppBundleContents: true,
            indexHiddenFiles: false
        )
        expect(opts1.fingerprint != opts2.fingerprint, "不同扫描配置应产生不同指纹")

        let idx = FileIndex()
        idx.replaceAll(
            directories: ["/a", "/a/sub", "/b"],
            entries: [
                FileEntry(name: "old.txt", parentIndex: 0, size: 10, mtime: 1, ctime: 1, flags: []),
                FileEntry(name: "sub.txt", parentIndex: 1, size: 20, mtime: 1, ctime: 1, flags: []),
                FileEntry(name: "keep.txt", parentIndex: 2, size: 30, mtime: 1, ctime: 1, flags: [])
            ],
            fsEventID: 123_456_789,
            optionsFingerprint: opts1.fingerprint
        )
        try idx.saveSnapshot(to: snapURL)

        let restored = FileIndex()
        expect(restored.loadSnapshot(from: snapURL), "快照应加载成功")
        expect(restored.lastFSEventID == 123_456_789, "快照应保留 lastFSEventID")
        expect(restored.optionsFingerprint == opts1.fingerprint, "快照应保留 optionsFingerprint")

        let changed = restored.applyIncrementalSync(
            flatUpdates: ["/a": [FileEntry(name: "fresh.txt", parentIndex: -1, size: 42, mtime: 2, ctime: 2, flags: [])]],
            deletedDirectories: ["/a/sub"],
            subtreeReplacements: [
                (
                    root: "/b",
                    directories: ["/b", "/b/nested"],
                    entries: [FileEntry(name: "nested.swift", parentIndex: 1, size: 99, mtime: 3, ctime: 3, flags: [])]
                )
            ],
            newEventID: 123_456_999
        )
        expect(changed, "增量同步应返回 true")
        expect(restored.lastFSEventID == 123_456_999, "增量同步后应推进 lastFSEventID")
        let snap = restored.snapshot()
        let fullPaths = Set(snap.entries.map { FileIndex.fullPath(for: $0, in: snap.directories) })
        expect(fullPaths == Set(["/a/fresh.txt", "/b/nested/nested.swift"]), "增量同步结果路径集合不符: \(fullPaths)")
    }

    runTest("MCP.ipcServerSearchAndSensitiveFilterAndBridge") {
        let index = FileIndex()
        index.replaceAll(
            directories: ["/Users/test/project", "/Users/test/.ssh", "/Users/test/other"],
            entries: [
                FileEntry(name: "Report.pdf", parentIndex: 0, size: 5000, mtime: 200, ctime: 100, flags: []),
                FileEntry(name: ".env", parentIndex: 0, size: 120, mtime: 300, ctime: 100, flags: [.isHidden]),
                FileEntry(name: "id_rsa", parentIndex: 1, size: 1600, mtime: 400, ctime: 100, flags: []),
                FileEntry(name: "secret.txt", parentIndex: 2, size: 800, mtime: 500, ctime: 100, flags: [])
            ]
        )

        let sockPath = "/tmp/anything_mcp_test_\(UUID().uuidString.prefix(8)).sock"
        let server = LocalIPCServer(
            fileIndex: index,
            socketPath: sockPath,
            policyProvider: {
                LocalIPCServer.SecurityPolicy(
                    allowedPaths: ["/Users/test/project", "/Users/test/.ssh"],
                    hideSensitivePaths: true
                )
            }
        )
        expect(server.start(), "LocalIPCServer 应成功启动并监听 Unix Socket")
        defer { server.stop() }

        let bridge = MCPBridge(socketPath: sockPath)

        let initResp = bridge.handleJSONLine(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#)
        expect(initResp?.contains("anything-mcp") == true, "initialize 应返回 serverInfo")

        let notifResp = bridge.handleJSONLine(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        expect(notifResp == nil, "notification 不应返回响应")

        let listResp = bridge.handleJSONLine(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        expect(listResp?.contains("search_files") == true && listResp?.contains("get_index_status") == true, "tools/list 应包含 search_files 与 get_index_status")

        let callResp = bridge.handleJSONLine(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_files","arguments":{"query":"","limit":20}}}"#)
        expect(callResp?.contains("Report.pdf") == true, "search_files 应命中 Report.pdf")
        expect(callResp?.contains("id_rsa") == false, "敏感文件 id_rsa 应被过滤")
        expect(callResp?.contains(".env") == false, "敏感文件 .env 应被过滤")
        expect(callResp?.contains("secret.txt") == false, "白名单外目录文件 secret.txt 应被过滤")

        let statusResp = bridge.handleJSONLine(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_index_status","arguments":{}}}"#)
        expect(statusResp?.contains("total_entries") == true, "get_index_status 应返回索引统计")
    }
}

// MARK: - 性能与资源压测采集（可复现、输出原始 CSV + 汇总 P50/P95/P99）

private func currentRSSMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return -1 }
    return Double(info.resident_size) / (1024.0 * 1024.0)
}

private func currentRusage() -> (user: Double, sys: Double, maxRSSMB: Double, nivcsw: Int, nvcsw: Int) {
    var ru = rusage()
    getrusage(RUSAGE_SELF, &ru)
    let user = Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1_000_000.0
    let sys = Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1_000_000.0
    let maxRSS = Double(ru.ru_maxrss) / (1024.0 * 1024.0)
    return (user, sys, maxRSS, ru.ru_nivcsw, ru.ru_nvcsw)
}

private func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
    return sorted[idx]
}

func runBenchmarks() {
    let logDir = URL(fileURLWithPath: "/tmp/anything_bench", isDirectory: true)
    try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    let csvURL = logDir.appendingPathComponent("bench_samples.csv")
    var csvLines = ["scenario,iteration,elapsed_ms,rss_mb"]

    print("\n=== PERFORMANCE & RESOURCE BENCHMARKS ===")
    let rssStart = currentRSSMB()
    let ruStart = currentRusage()

    let entryCount = 200_000
    let dirCount = 5_000
    var dirs: [String] = []
    dirs.reserveCapacity(dirCount)
    for i in 0..<dirCount {
        dirs.append("/Users/test/project_\(i % 40)/module_\(i % 25)/dir_\(i)")
    }
    let exts = ["swift", "pdf", "png", "mp4", "md", "zip", "json", "txt", "mp3", "app"]
    var entries: [FileEntry] = []
    entries.reserveCapacity(entryCount)
    for i in 0..<entryCount {
        let ext = exts[i % exts.count]
        let isDir = (i % 15 == 0)
        let name = isDir ? "folder_\(i)" : "file_report_\(i).\(ext)"
        let flags: FileEntry.Flags = isDir ? [.isDirectory] : (ext == "app" ? [.isExecutable] : [])
        entries.append(
            FileEntry(
                name: name,
                parentIndex: Int32(i % dirCount),
                size: isDir ? 0 : Int64((i * 137) % 10_000_000),
                mtime: Int64(1700000000 + (i % 500_000)),
                ctime: Int64(1699000000 + (i % 500_000)),
                flags: flags
            )
        )
    }

    let index = FileIndex()
    index.replaceAll(directories: dirs, entries: entries)
    let rssAfterIndex = currentRSSMB()
    print(String(format: "Index built: %d entries, %d dirs | RSS start=%.1f MB -> after_index=%.1f MB (+%.1f MB)",
                 entryCount, dirCount, rssStart, rssAfterIndex, rssAfterIndex - rssStart))

    let snapURL = logDir.appendingPathComponent("bench_index.bin")
    var saveTimes: [Double] = []
    var loadTimes: [Double] = []
    for iter in 0..<5 {
        let t0 = CFAbsoluteTimeGetCurrent()
        try? index.saveSnapshot(to: snapURL)
        saveTimes.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        csvLines.append("snapshot_save,\(iter),\(String(format: "%.3f", saveTimes.last!)),\(String(format: "%.2f", currentRSSMB()))")

        let coldIndex = FileIndex()
        let t1 = CFAbsoluteTimeGetCurrent()
        _ = coldIndex.loadSnapshot(from: snapURL)
        loadTimes.append((CFAbsoluteTimeGetCurrent() - t1) * 1000.0)
        csvLines.append("snapshot_load,\(iter),\(String(format: "%.3f", loadTimes.last!)),\(String(format: "%.2f", currentRSSMB()))")
    }
    let snapBytes = (try? FileManager.default.attributesOfItem(atPath: snapURL.path)[.size] as? Int64) ?? 0
    print(String(format: "Snapshot size: %.2f MB | save P50=%.1f ms P95=%.1f ms | load P50=%.1f ms P95=%.1f ms",
                 Double(snapBytes) / (1024.0 * 1024.0),
                 percentile(saveTimes.sorted(), 0.50), percentile(saveTimes.sorted(), 0.95),
                 percentile(loadTimes.sorted(), 0.50), percentile(loadTimes.sorted(), 0.95)))

    let engine = SearchEngine()
    let queries: [SearchEngine.SearchQuery] = [
        .init(text: "report_1234", matchPath: false, category: .all, sortColumn: .name, sortAscending: true),
        .init(text: "report pdf !100", matchPath: false, category: .all, sortColumn: .size, sortAscending: false),
        .init(text: "module_5 report_9", matchPath: true, category: .all, sortColumn: .mtime, sortAscending: false),
        .init(text: "report_5*.png | report_6*.md", matchPath: false, category: .all, sortColumn: .name, sortAscending: true)
    ]

    for w in 0..<5 {
        _ = engine.execute(query: queries[w % queries.count], index: index, isCancelled: { false })
    }

    var searchLatencies: [Double] = []
    var rssSamples: [(t: Double, rss: Double)] = []
    let tBenchStart = CFAbsoluteTimeGetCurrent()
    let totalQueries = 120
    for i in 0..<totalQueries {
        let q = queries[i % queries.count]
        let t0 = CFAbsoluteTimeGetCurrent()
        let res = engine.execute(query: q, index: index, isCancelled: { false })
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        searchLatencies.append(ms)
        let rss = currentRSSMB()
        rssSamples.append((CFAbsoluteTimeGetCurrent() - tBenchStart, rss))
        csvLines.append("search_q\(i % queries.count),\(i),\(String(format: "%.3f", ms)),\(String(format: "%.2f", rss))")
        _ = res.totalCount
    }
    let benchDuration = CFAbsoluteTimeGetCurrent() - tBenchStart
    let sortedLat = searchLatencies.sorted()
    let throughput = Double(totalQueries) / benchDuration
    print(String(format: "Search (200k entries, %d queries, warmup=5): P50=%.2f ms P95=%.2f ms P99=%.2f ms | throughput=%.2f qps | duration=%.2fs",
                 totalQueries,
                 percentile(sortedLat, 0.50), percentile(sortedLat, 0.95), percentile(sortedLat, 0.99),
                 throughput, benchDuration))

    let n = Double(rssSamples.count)
    let meanX = rssSamples.map(\.t).reduce(0, +) / n
    let meanY = rssSamples.map(\.rss).reduce(0, +) / n
    var num = 0.0, den = 0.0
    for s in rssSamples {
        let dx = s.t - meanX
        num += dx * (s.rss - meanY)
        den += dx * dx
    }
    let slopeMBPerSec = den > 0 ? (num / den) : 0
    let slopeMBPerHour = slopeMBPerSec * 3600.0

    let scanner = FastScanner()
    var scanTimes: [Double] = []
    for iter in 0..<5 {
        let r = scanner.scan(options: .init(
            includePaths: [FileManager.default.currentDirectoryPath],
            excludePaths: [FileManager.default.currentDirectoryPath + "/.build"],
            indexAppBundleContents: false,
            indexHiddenFiles: false
        ))
        scanTimes.append(r.elapsedSeconds * 1000.0)
        csvLines.append("fastscan_repo,\(iter),\(String(format: "%.3f", scanTimes.last!)),\(String(format: "%.2f", currentRSSMB()))")
    }
    print(String(format: "FastScanner repo (5 runs): P50=%.2f ms P95=%.2f ms",
                 percentile(scanTimes.sorted(), 0.50), percentile(scanTimes.sorted(), 0.95)))

    let ruEnd = currentRusage()
    let rssEnd = currentRSSMB()
    print(String(format: "CPU rusage delta: user=%.3fs sys=%.3fs | vol_ctx_sw=+%d invol_ctx_sw=+%d",
                 ruEnd.user - ruStart.user, ruEnd.sys - ruStart.sys,
                 ruEnd.nvcsw - ruStart.nvcsw, ruEnd.nivcsw - ruStart.nivcsw))
    print(String(format: "Memory: steady_rss=%.2f MB peak_rss=%.2f MB slope=%.2f MB/h (over %d queries, %.2fs)",
                 rssEnd, ruEnd.maxRSSMB, slopeMBPerHour, totalQueries, benchDuration))

    try? csvLines.joined(separator: "\n").write(to: csvURL, atomically: true, encoding: .utf8)
    print("Raw samples saved to: \(csvURL.path)")
}

// MARK: - 主入口

runAllTests()
print("\nSummary: \(totalTests - failedTests)/\(totalTests) passed, \(failedTests) failed")
if !failureMessages.isEmpty {
    for msg in failureMessages {
        print("  -> \(msg)")
    }
    exit(1)
}
if CommandLine.arguments.contains("--bench") {
    runBenchmarks()
}
