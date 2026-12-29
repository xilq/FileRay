import AppKit
import AnythingCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let fileIndex = FileIndex()
    private let scanner = FastScanner()
    private let hotKeyManager = HotKeyManager()
    private var fsEventsMonitor: FSEventsMonitor?
    private var ipcServer: LocalIPCServer?

    private var mainWindowController: MainWindowController!
    private var settingsWindowController: SettingsWindowController!
    private var statusItem: NSStatusItem!

    private let scanQueue = DispatchQueue(label: "com.local.Anything.Scan", qos: .userInitiated)
    private let snapshotQueue = DispatchQueue(label: "com.local.Anything.Snapshot", qos: .utility)
    private let scanLock = NSLock()
    private var scanGeneration: UInt64 = 0
    private var isScanning: Bool = false

    // 闲时节约内存调度
    private var idleCheckTimer: Timer?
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
            DispatchQueue.main.async {
                if loadedSnapshot {
                    self.mainWindowController.refreshSearch(immediate: true)
                    if AppSettings.shared.scanOnStartup {
                        self.startSmartStartupSync()
                    } else {
                        self.startFSEvents()
                        self.mainWindowController.setIndexingState(isIndexing: false)
                    }
                } else {
                    self.startFullScan(isStartupSync: true)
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
        alert.messageText = "请先将 Anything 移至「应用程序」文件夹"
        alert.informativeText = """
        当前应用正运行在 macOS 临时隔离路径（App Translocation）下。如果在运行期间移动或删除原安装包，系统会强制终止程序，且开机启动与磁盘权限也无法正常持久生效。

        请先退出本应用，将 Anything.app 拖入「应用程序」文件夹后再重新打开。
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

    func applicationWillTerminate(_ notification: Notification) {
        idleCheckTimer?.invalidate()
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
            NSColor.labelColor.setStroke()
            NSColor.labelColor.setFill()

            // 极简几何 "A" 字双斜边
            let aPath = NSBezierPath()
            aPath.lineWidth = 2.0
            aPath.lineCapStyle = .round
            aPath.lineJoinStyle = .round
            aPath.move(to: NSPoint(x: 4.2, y: 2.8))
            aPath.line(to: NSPoint(x: 9.0, y: 15.2))
            aPath.line(to: NSPoint(x: 13.8, y: 2.8))
            aPath.stroke()

            // 穿透双斜边的水平扫描光条（标志性特征）
            let scanBar = NSBezierPath(
                roundedRect: NSRect(x: 2.0, y: 6.3, width: 14.0, height: 1.9),
                xRadius: 0.95,
                yRadius: 0.95
            )
            scanBar.fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = makeMenuBarTemplateIcon()
            button.toolTip = "Anything — 全局快捷键 ⌥Space"
        }

        let menu = NSMenu()
        let showItem = NSMenuItem(title: "显示 Anything（⌥Space）", action: #selector(showMainWindow), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)

        let rescanItem = NSMenuItem(title: "同步扫描磁盘", action: #selector(rescanAction), keyEquivalent: "")
        rescanItem.target = self
        menu.addItem(rescanItem)

        let settingsItem = NSMenuItem(title: "设置…", action: #selector(openSettingsAction), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 Anything", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // 应用菜单
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 Anything", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let prefsItem = NSMenuItem(title: "设置…", action: #selector(openSettingsAction), keyEquivalent: ",")
        prefsItem.target = self
        appMenu.addItem(prefsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 Anything", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 Anything", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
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
