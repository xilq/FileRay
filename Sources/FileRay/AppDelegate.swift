import AppKit
import FileRayCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let fileIndex = FileIndex()
    private let scanner = FastScanner()
    private let hotKeyManager = HotKeyManager()
    private var fsEventsMonitor: FSEventsMonitor?
    private var ipcServer: LocalIPCServer?

    private var mainWindowController: MainWindowController!
    private var settingsWindowController: SettingsWindowController!
    private var statusItem: NSStatusItem!

    private let scanQueue = DispatchQueue(label: "com.local.FileRay.Scan", qos: .userInitiated)
    private let snapshotQueue = DispatchQueue(label: "com.local.FileRay.Snapshot", qos: .utility)
    private let scanLock = NSLock()
    private var scanGeneration: UInt64 = 0
    private var isScanning: Bool = false

    // 闲时节约内存调度
    private var idleCheckTimer: Timer?
    private var fdaPollTimer: Timer?
    private var awaitingFDAForInitialScan: Bool = false
    private var lastActivityTime: Date = Date()
    private var didReleaseIdleMemory: Bool = false
    private var didCompleteStartup: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        applyApplicationIcon()

        guard checkAppTranslocationAndPromptIfNeeded() else {
            return
        }
        didCompleteStartup = true

        mainWindowController = MainWindowController(
            fileIndex: fileIndex,
            onOpenSettings: { [weak self] in
                self?.settingsWindowController.showSettings(initialTabIndex: 0)
            },
            onOpenFilterSettings: { [weak self] in
                self?.settingsWindowController.showSettings(initialTabIndex: 3)
            },
            onUserActivity: { [weak self] in
                self?.markUserActivity()
            }
        )
        settingsWindowController = SettingsWindowController { [weak self] needsRescan in
            guard let self else { return }
            self.mainWindowController.applySettingsChanges()
            self.syncMCPServerState()
            if needsRescan {
                self.startFullScan(isStartupSync: false)
            }
        }

        setupMainMenu()
        setupStatusItem()
        startIdleMemoryTimer()
        syncMCPServerState()

        hotKeyManager.registerDefault { [weak self] in
            self?.markUserActivity()
            self?.mainWindowController.toggleWindowVisibility()
        }

        fsEventsMonitor = FSEventsMonitor { [weak self] changedDirs in
            self?.handleDirectoryChanges(changedDirs)
        }

        if !AppSettings.shared.startHiddenInMenuBar {
            mainWindowController.showAndFocusSearch()
        }
        mainWindowController.setIndexingState(isIndexing: true, message: "正在读取索引快照…")

        // 先后台秒读快照以便立即可搜，随后按配置在启动前执行一次同步扫描避免未同步
        scanQueue.async { [weak self] in
            guard let self else { return }
            let loadedSnapshot = self.fileIndex.loadSnapshot { loaded, total in
                let pct = total > 0 ? Int((Double(loaded) / Double(total)) * 100.0) : 0
                DispatchQueue.main.async {
                    self.mainWindowController.setIndexingState(
                        isIndexing: true,
                        message: "正在读取索引快照… \(loaded.formatted()) / \(total.formatted()) (\(pct)%)"
                    )
                }
            }
            let hasFDA = FDAChecker.hasFullDiskAccess()
            DispatchQueue.main.async {
                if loadedSnapshot {
                    self.mainWindowController.refreshSearch(immediate: true)
                    if AppSettings.shared.scanOnStartup {
                        self.startSmartStartupSync()
                    } else {
                        self.startFSEvents()
                        self.mainWindowController.setIndexingState(isIndexing: false)
                    }
                } else if hasFDA {
                    self.startFullScan(isStartupSync: true)
                } else {
                    self.promptInitialFDABeforeFirstScan()
                }
            }
        }
    }

    private func checkAppTranslocationAndPromptIfNeeded() -> Bool {
        guard Bundle.main.bundlePath.contains("/AppTranslocation/") else {
            return true
        }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "请先将 FileRay 移至「应用程序」文件夹"
        alert.informativeText = """
        当前应用正运行在 macOS 临时隔离路径（App Translocation）下。如果在运行期间移动或删除原安装包，系统会强制终止程序，且开机启动与磁盘权限也无法正常持久生效。

        请先退出本应用，将 FileRay.app 拖入「应用程序」文件夹后再重新打开。
        """
        alert.addButton(withTitle: "打开「应用程序」并退出")
        alert.addButton(withTitle: "退出")
        alert.addButton(withTitle: "仍然继续")

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
            NSApp.terminate(nil)
            return false
        case .alertSecondButtonReturn:
            NSApp.terminate(nil)
            return false
        default:
            return true
        }
    }

    private func applyApplicationIcon() {
        if let url = Bundle.module.url(forResource: "AppIcon", withExtension: "png"),
           let icon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = icon
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard didCompleteStartup else { return }
        mainWindowController.updateFDAWarning()
        settingsWindowController.refreshPermissionsIfVisible()
        checkFDAAndResumeInitialScanIfReady()
    }

    func applicationWillTerminate(_ notification: Notification) {
        idleCheckTimer?.invalidate()
        fdaPollTimer?.invalidate()
        ipcServer?.stop()
        ipcServer = nil
        if let latestID = fsEventsMonitor?.latestEventID, latestID > 0 {
            fileIndex.updateLastFSEventID(latestID)
        }
        fsEventsMonitor?.stop()
        hotKeyManager.unregister()
        if didCompleteStartup {
            try? fileIndex.saveSnapshot()
        }
    }

    private func promptInitialFDABeforeFirstScan() {
        mainWindowController.setIndexingState(isIndexing: false)
        mainWindowController.updateFDAWarning()

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "建议先开启「完全磁盘访问权限」"
        alert.informativeText = """
        开启完全磁盘访问权限后，FileRay 可一次性索引桌面、文稿、下载、iCloud 与图库等所有受保护目录，避免系统连续弹出多个单目录授权窗口。

        在系统设置中开启开关后返回 FileRay 将自动开始首次扫描；您也可以暂不开启，后续随时在「设置 → 常规」中查看或管理单目录权限。
        """
        alert.addButton(withTitle: "前往系统设置开启（推荐）")
        alert.addButton(withTitle: "暂不开启，使用受限权限扫描")

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            awaitingFDAForInitialScan = true
            mainWindowController.setIndexingState(
                isIndexing: true,
                message: "等待开启「完全磁盘访问权限」… 开启后将自动开始扫描"
            )
            FDAChecker.openSystemSettings()
            startFDAPollTimer()
        } else {
            awaitingFDAForInitialScan = false
            FDAChecker.markAllExistingFoldersPrompted()
            startFullScan(isStartupSync: true)
        }
    }

    private func startFDAPollTimer() {
        fdaPollTimer?.invalidate()
        fdaPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.checkFDAAndResumeInitialScanIfReady()
        }
    }

    private func checkFDAAndResumeInitialScanIfReady() {
        guard awaitingFDAForInitialScan else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let granted = FDAChecker.hasFullDiskAccess()
            guard granted else { return }
            DispatchQueue.main.async {
                guard let self, self.awaitingFDAForInitialScan else { return }
                self.awaitingFDAForInitialScan = false
                self.fdaPollTimer?.invalidate()
                self.fdaPollTimer = nil
                self.mainWindowController.updateFDAWarning()
                self.settingsWindowController.refreshPermissionsIfVisible()
                self.startFullScan(isStartupSync: true)
            }
        }
    }

    private func syncMCPServerState() {
        if AppSettings.shared.mcpEnabled {
            if ipcServer == nil {
                let server = LocalIPCServer(fileIndex: fileIndex)
                if server.start() {
                    ipcServer = server
                }
            }
        } else {
            ipcServer?.stop()
            ipcServer = nil
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        markUserActivity()
        mainWindowController.showAndFocusSearch()
        return true
    }

    // MARK: - 闲时节约内存

    private func markUserActivity() {
        lastActivityTime = Date()
        didReleaseIdleMemory = false
    }

    private func startIdleMemoryTimer() {
        idleCheckTimer?.invalidate()
        idleCheckTimer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            self?.checkIdleMemorySaver()
        }
    }

    private func checkIdleMemorySaver() {
        let s = AppSettings.shared
        guard s.idleMemorySaverEnabled, !didReleaseIdleMemory else { return }

        scanLock.lock()
        let scanningNow = isScanning
        scanLock.unlock()
        guard !scanningNow else { return }

        let windowHidden = !(mainWindowController.window?.isVisible ?? false)
        let idleSeconds = Date().timeIntervalSince(lastActivityTime)
        let thresholdSeconds = TimeInterval(s.idleMemorySaverMinutes * 60)

        if windowHidden && idleSeconds >= thresholdSeconds {
            fileIndex.releaseSearchArena()
            MetadataCache.shared.clearCaches()
            mainWindowController.releaseHiddenTabSnapshots()
            didReleaseIdleMemory = true
        }
    }

    // MARK: - Menu Bar 常驻

    private func makeMenuBarTemplateIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            guard let cg = NSGraphicsContext.current?.cgContext else { return false }
            let color = NSColor.labelColor.cgColor
            cg.setStrokeColor(color)
            cg.setFillColor(color)
            cg.setAllowsAntialiasing(true)
            cg.setShouldAntialias(true)

            // 沿 45° 对角轴线组合：右下放大镜手柄 + 中央放大镜圆环 + 向左上收尖的激光剑刃
            let cx: CGFloat = 10.6
            let cy: CGFloat = 7.4
            let r: CGFloat = 4.15
            let ringWidth: CGFloat = 1.85
            let invSqrt2: CGFloat = 1.0 / sqrt(2.0)

            // 1. 放大镜手柄（右下 45°）
            let handleStart = CGPoint(
                x: cx + (r + ringWidth * 0.25) * invSqrt2,
                y: cy - (r + ringWidth * 0.25) * invSqrt2
            )
            let handleEnd = CGPoint(x: 16.0, y: 2.0)
            cg.setLineCap(.round)
            cg.setLineWidth(2.45)
            cg.move(to: handleStart)
            cg.addLine(to: handleEnd)
            cg.strokePath()

            // 2. 放大镜镜环
            cg.setLineWidth(ringWidth)
            cg.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            cg.strokePath()

            // 3. 从镜面正中向左上收尖射出的激光光束（类光剑刃）
            let bladeBase = CGPoint(x: cx, y: cy)
            let bladeTip = CGPoint(x: 1.5, y: 16.5)
            let baseHalfW: CGFloat = 1.15
            let tipHalfW: CGFloat = 0.18

            let blade = CGMutablePath()
            blade.move(to: CGPoint(x: bladeBase.x + invSqrt2 * baseHalfW, y: bladeBase.y + invSqrt2 * baseHalfW))
            blade.addLine(to: CGPoint(x: bladeTip.x + invSqrt2 * tipHalfW, y: bladeTip.y + invSqrt2 * tipHalfW))
            blade.addLine(to: CGPoint(x: bladeTip.x - invSqrt2 * tipHalfW, y: bladeTip.y - invSqrt2 * tipHalfW))
            blade.addLine(to: CGPoint(x: bladeBase.x - invSqrt2 * baseHalfW, y: bladeBase.y - invSqrt2 * baseHalfW))
            blade.closeSubpath()
            cg.addPath(blade)
            cg.fillPath()

            cg.addEllipse(in: CGRect(
                x: bladeBase.x - baseHalfW,
                y: bladeBase.y - baseHalfW,
                width: baseHalfW * 2,
                height: baseHalfW * 2
            ))
            cg.fillPath()
            return true
        }
        image.isTemplate = true
        return image
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = makeMenuBarTemplateIcon()
            button.toolTip = "FileRay — 全局快捷键 ⌥Space"
        }

        let menu = NSMenu()
        let showItem = NSMenuItem(title: "显示 FileRay（⌥Space）", action: #selector(showMainWindow), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)

        let rescanItem = NSMenuItem(title: "同步扫描磁盘", action: #selector(rescanAction), keyEquivalent: "")
        rescanItem.target = self
        menu.addItem(rescanItem)

        let settingsItem = NSMenuItem(title: "设置…", action: #selector(openSettingsAction), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 FileRay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // 应用菜单
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 FileRay", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let prefsItem = NSMenuItem(title: "设置…", action: #selector(openSettingsAction), keyEquivalent: ",")
        prefsItem.target = self
        appMenu.addItem(prefsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 FileRay", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 FileRay", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // 文件菜单（含标签页操作）
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "文件")
        let newTabItem = NSMenuItem(title: "新建搜索标签页", action: #selector(newTabAction), keyEquivalent: "t")
        newTabItem.target = self
        fileMenu.addItem(newTabItem)
        let closeTabItem = NSMenuItem(title: "关闭标签页 / 隐藏窗口", action: #selector(closeTabOrWindowAction), keyEquivalent: "w")
        closeTabItem.target = self
        fileMenu.addItem(closeTabItem)
        fileMenu.addItem(.separator())
        let rescanItem = NSMenuItem(title: "同步扫描磁盘", action: #selector(rescanAction), keyEquivalent: "r")
        rescanItem.target = self
        fileMenu.addItem(rescanItem)
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // 编辑菜单（保证搜索框支持 ⌘C/⌘V/⌘X/⌘A/⌘Z）
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // 搜索菜单（Everything 快捷开关）
        let searchMenuItem = NSMenuItem()
        let searchMenu = NSMenu(title: "搜索")
        let findItem = NSMenuItem(title: "聚焦搜索框", action: #selector(focusSearchAction), keyEquivalent: "f")
        findItem.target = self
        searchMenu.addItem(findItem)
        searchMenu.addItem(.separator())

        let caseItem = NSMenuItem(title: "切换区分大小写", action: #selector(toggleMatchCaseAction), keyEquivalent: "C")
        caseItem.keyEquivalentModifierMask = [.command, .shift]
        caseItem.target = self
        searchMenu.addItem(caseItem)

        let regexItem = NSMenuItem(title: "切换正则表达式", action: #selector(toggleRegexAction), keyEquivalent: "R")
        regexItem.keyEquivalentModifierMask = [.command, .shift]
        regexItem.target = self
        searchMenu.addItem(regexItem)

        let pathItem = NSMenuItem(title: "切换匹配路径", action: #selector(toggleMatchPathAction), keyEquivalent: "P")
        pathItem.keyEquivalentModifierMask = [.command, .shift]
        pathItem.target = self
        searchMenu.addItem(pathItem)

        searchMenuItem.submenu = searchMenu
        mainMenu.addItem(searchMenuItem)

        NSApp.mainMenu = mainMenu
    }

    // MARK: - 扫描与 FSEvents

    private func currentScanOptions() -> FastScanner.ScanOptions {
        let s = AppSettings.shared
        return FastScanner.ScanOptions(
            includePaths: s.includePaths,
            excludePaths: s.excludePaths,
            indexAppBundleContents: s.indexAppBundleContents,
            indexHiddenFiles: s.indexHiddenFiles,
            excludedExtensions: s.excludedExtensions
        )
    }

    /// 智能启动同步：优先通过 macOS FSEvents 持久化日志仅重扫离线期间变更的目录（毫秒级），
    /// 若无有效快照、配置有变或系统日志发生回绕/丢弃，则自动回退到多核并行全量扫描。
    private func startSmartStartupSync() {
        let options = currentScanOptions()
        let savedEventID = fileIndex.lastFSEventID
        let savedFP = fileIndex.optionsFingerprint
        guard savedEventID > 0, savedFP == options.fingerprint else {
            startFullScan(isStartupSync: true)
            return
        }

        scanLock.lock()
        scanGeneration &+= 1
        let gen = scanGeneration
        isScanning = true
        scanLock.unlock()

        DispatchQueue.main.async {
            self.mainWindowController.setIndexingState(isIndexing: true, message: "正在通过系统日志极速同步…")
        }

        FSEventsMonitor.replayChangesSince(eventID: savedEventID, paths: options.includePaths) { [weak self] replay in
            guard let self else { return }
            self.scanQueue.async {
                self.scanLock.lock()
                let cancelled = (self.scanGeneration != gen)
                self.scanLock.unlock()
                guard !cancelled else { return }

                if replay.requiresFullScan || replay.changedDirectories.count > 12_000 {
                    DispatchQueue.main.async {
                        self.startFullScan(isStartupSync: true)
                    }
                    return
                }

                let totalChanged = replay.changedDirectories.count + replay.subtreeRescanDirectories.count
                if totalChanged > 0 {
                    DispatchQueue.main.async {
                        self.mainWindowController.setIndexingState(
                            isIndexing: true,
                            message: "正在增量同步 \(totalChanged.formatted()) 个变更目录…"
                        )
                    }
                }

                let (flatUpdates, deletedDirs) = self.scanner.scanDirectoriesFlatParallel(
                    dirPaths: replay.changedDirectories,
                    options: options
                )

                var subtreeReplacements: [(root: String, directories: [String], entries: [FileEntry])] = []
                var extraDeleted: [String] = deletedDirs
                for subRoot in replay.subtreeRescanDirectories {
                    guard !self.scanner.isPathExcluded(subRoot, options: options) else { continue }
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: subRoot, isDirectory: &isDir), isDir.boolValue {
                        var subOpts = options
                        subOpts.includePaths = [subRoot]
                        let res = self.scanner.scan(options: subOpts)
                        if !res.cancelled {
                            subtreeReplacements.append((subRoot, res.directories, res.entries))
                        }
                    } else {
                        extraDeleted.append(subRoot)
                    }
                }

                let changed = self.fileIndex.applyIncrementalSync(
                    flatUpdates: flatUpdates,
                    deletedDirectories: extraDeleted,
                    subtreeReplacements: subtreeReplacements,
                    newEventID: replay.latestEventID
                )

                self.scanLock.lock()
                if self.scanGeneration == gen {
                    self.isScanning = false
                }
                self.scanLock.unlock()

                DispatchQueue.main.async {
                    self.mainWindowController.setIndexingState(isIndexing: false)
                    if changed {
                        self.mainWindowController.refreshSearch(immediate: true)
                    }
                    self.startFSEvents()
                }

                if changed {
                    self.snapshotQueue.async {
                        try? self.fileIndex.saveSnapshot()
                    }
                }
            }
        }
    }

    private func startFullScan(isStartupSync: Bool) {
        let options = currentScanOptions()
        let preScanEventID = FSEventsMonitor.currentSystemEventID()

        scanLock.lock()
        scanGeneration &+= 1
        let gen = scanGeneration
        isScanning = true
        scanLock.unlock()

        let prefix = isStartupSync ? "正在全量同步扫描…" : "正在重建文件索引…"
        DispatchQueue.main.async {
            self.mainWindowController.setIndexingState(isIndexing: true, message: prefix)
        }

        scanQueue.async { [weak self] in
            guard let self else { return }

            let result = self.scanner.scan(
                options: options,
                isCancelled: {
                    self.scanLock.lock()
                    let cancelled = (self.scanGeneration != gen)
                    self.scanLock.unlock()
                    return cancelled
                },
                onProgress: { count, currentDir in
                    DispatchQueue.main.async {
                        self.mainWindowController.setIndexingState(
                            isIndexing: true,
                            message: "\(prefix) 已扫描 \(count.formatted()) 个对象  (\(currentDir))"
                        )
                    }
                }
            )

            self.scanLock.lock()
            if self.scanGeneration == gen {
                self.isScanning = false
            }
            self.scanLock.unlock()

            guard !result.cancelled else { return }

            self.fileIndex.replaceAll(
                directories: result.directories,
                entries: result.entries,
                fsEventID: preScanEventID,
                optionsFingerprint: options.fingerprint
            )

            DispatchQueue.main.async {
                self.mainWindowController.setIndexingState(isIndexing: false)
                self.mainWindowController.refreshSearch(immediate: true)
                self.startFSEvents()
            }

            self.snapshotQueue.async {
                try? self.fileIndex.saveSnapshot()
            }
        }
    }

    private func startFSEvents() {
        let paths = AppSettings.shared.includePaths
        scanQueue.async { [weak self] in
            self?.fsEventsMonitor?.start(paths: paths)
        }
    }

    private func handleDirectoryChanges(_ dirs: [String]) {
        let options = currentScanOptions()
        scanQueue.async { [weak self] in
            guard let self else { return }
            let filteredDirs = dirs.filter { !self.scanner.isPathExcluded($0, options: options) }
            guard !filteredDirs.isEmpty else { return }

            var changed = false
            var batchUpdates: [String: [FileEntry]] = [:]
            for dir in filteredDirs {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue {
                    let updated = self.scanner.scanSingleDirectoryFlat(
                        dirPath: dir,
                        parentIndex: -1,
                        options: options
                    )
                    batchUpdates[dir] = updated
                } else {
                    if self.fileIndex.removePath(dir) {
                        changed = true
                    }
                }
            }
            if !batchUpdates.isEmpty {
                if self.fileIndex.batchUpdateDirectories(batchUpdates) {
                    changed = true
                }
            }
            if let latestID = self.fsEventsMonitor?.latestEventID, latestID > 0 {
                self.fileIndex.updateLastFSEventID(latestID)
            }
            if changed {
                DispatchQueue.main.async {
                    self.mainWindowController.notifyIndexUpdatedFromFSEvents()
                }
            }
        }
    }

    // MARK: - Actions

    @objc private func showMainWindow() {
        markUserActivity()
        mainWindowController.showAndFocusSearch()
    }

    @objc private func focusSearchAction() {
        markUserActivity()
        mainWindowController.showAndFocusSearch()
        mainWindowController.focusSearchField()
    }

    @objc private func newTabAction() {
        markUserActivity()
        mainWindowController.showAndFocusSearch()
        mainWindowController.createNewTab()
    }

    @objc private func closeTabOrWindowAction() {
        markUserActivity()
        mainWindowController.closeActiveTabOrHideWindow()
    }

    @objc private func toggleMatchCaseAction() {
        markUserActivity()
        mainWindowController.toggleMatchCaseFromMenu()
    }

    @objc private func toggleRegexAction() {
        markUserActivity()
        mainWindowController.toggleRegexFromMenu()
    }

    @objc private func toggleMatchPathAction() {
        markUserActivity()
        mainWindowController.toggleMatchPathFromMenu()
    }

    @objc private func rescanAction() {
        markUserActivity()
        startFullScan(isStartupSync: false)
    }

    @objc private func openSettingsAction() {
        markUserActivity()
        settingsWindowController.showSettings(initialTabIndex: 0)
    }
}
