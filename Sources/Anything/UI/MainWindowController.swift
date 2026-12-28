import AppKit
import QuickLookUI
import AnythingCore

/// 主窗口控制器的表格视图子类，支持空格键快速查看、回车打开、⌘C 复制路径、⌘⌫ 移到废纸篓等原生按键。
private final class ResultsTableView: NSTableView {
    var onSpaceKey: (() -> Void)?
    var onReturnKey: (() -> Void)?
    var onCopyPath: (() -> Void)?
    var onTrashSelection: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 49 where flags.isEmpty: // Space
            onSpaceKey?()
        case 36, 76: // Return / Enter
            if flags.isEmpty {
                onReturnKey?()
            } else {
                super.keyDown(with: event)
            }
        case 8 where flags == [.command]: // ⌘C
            onCopyPath?()
        case 51 where flags == [.command]: // ⌘Delete
            onTrashSelection?()
        default:
            super.keyDown(with: event)
        }
    }
}

/// 单个搜索标签页的独立状态
private final class SearchTabState {
    let id = UUID()
    var queryText: String = ""
    var matchPath: Bool = AppSettings.shared.matchPath
    var matchCase: Bool = AppSettings.shared.matchCase
    var useRegex: Bool = AppSettings.shared.useRegex
    var category: FileCategory = .all
    var customFilterID: String? = nil
    var sortColumn: SortColumn = .name
    var sortAscending: Bool = true

    var displayedIndices: [Int] = []
    var snapshotDirs: [String] = []
    var snapshotEntries: [FileEntry] = []
    var lastExecutedQuery: SearchEngine.SearchQuery?
    var lastExecutedIndexVersion: UInt64 = 0
    var regexError: String? = nil

    func displayTitle(customFilters: [CustomFilter]) -> String {
        let trimmed = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed.count > 18 ? String(trimmed.prefix(18)) + "…" : trimmed
        }
        if let cid = customFilterID, let cf = customFilters.first(where: { $0.id == cid }) {
            return cf.name
        }
        if category != .all {
            return category.title
        }
        return "全部文件"
    }
}

/// 经典 Everything 风格独立主窗口：
/// 顶部搜索标签页栏 + 搜索框（含区分大小写 / 正则 / 匹配路径 / 自定义筛选器）
/// 同步扫描状态横幅（扫描时清晰展示实时进度）
/// 中间 6 列高密度虚拟滚动 `NSTableView`
/// 底部极简状态栏（对象数、搜索进度、权限提示）
final class MainWindowController: NSWindowController,
    NSWindowDelegate,
    NSTableViewDataSource,
    NSTableViewDelegate,
    NSSearchFieldDelegate,
    NSMenuDelegate,
    QLPreviewPanelDataSource,
    QLPreviewPanelDelegate {

    private enum ColumnID {
        static let name  = NSUserInterfaceItemIdentifier("name")
        static let path  = NSUserInterfaceItemIdentifier("path")
        static let size  = NSUserInterfaceItemIdentifier("size")
        static let type  = NSUserInterfaceItemIdentifier("type")
        static let mtime = NSUserInterfaceItemIdentifier("mtime")
        static let ctime = NSUserInterfaceItemIdentifier("ctime")
    }

    private struct ColumnSpec {
        let id: NSUserInterfaceItemIdentifier
        let title: String
        let width: CGFloat
        let minWidth: CGFloat
        let alignment: NSTextAlignment
    }

    private static let columnSpecs: [ColumnSpec] = [
        ColumnSpec(id: ColumnID.name,  title: "名称",     width: 260, minWidth: 100, alignment: .left),
        ColumnSpec(id: ColumnID.path,  title: "路径",     width: 340, minWidth: 120, alignment: .left),
        ColumnSpec(id: ColumnID.size,  title: "大小",     width: 90,  minWidth: 65,  alignment: .right),
        ColumnSpec(id: ColumnID.type,  title: "文件类型", width: 120, minWidth: 70,  alignment: .left),
        ColumnSpec(id: ColumnID.mtime, title: "修改时间", width: 145, minWidth: 110, alignment: .left),
        ColumnSpec(id: ColumnID.ctime, title: "创建时间", width: 145, minWidth: 110, alignment: .left)
    ]

    private let fileIndex: FileIndex
    private let searchEngine = SearchEngine()
    private let onOpenSettings: () -> Void
    private let onOpenFilterSettings: () -> Void
    private let onUserActivity: () -> Void

    // 并发队列 + generation 取消，确保新按键/筛选切换永远无需等待旧查询结束
    private let searchQueue = DispatchQueue(label: "com.local.Anything.Search", qos: .userInteractive, attributes: .concurrent)
    private let generationLock = NSLock()
    private var searchGeneration: UInt64 = 0

    // 多标签页状态
    private var tabs: [SearchTabState] = [SearchTabState()]
    private var activeTabIndex: Int = 0
    private var activeTab: SearchTabState { tabs[activeTabIndex] }

    private var isIndexing: Bool = false
    private var isSearching: Bool = false
    private var searchProgressMessage: String = ""
    private var fsEventsRefreshItem: DispatchWorkItem?
    private var pendingFSEventsRefresh: Bool = false

    // UI 控件：标签栏
    private let tabBarContainer = NSView()
    private let tabStackView = NSStackView()
    private let newTabButton = NSButton(title: "+", target: nil, action: nil)

    // UI 控件：顶部搜索栏
    private let searchField = NSSearchField()
    private let matchCaseButton = NSButton(title: "Aa", target: nil, action: nil)
    private let regexButton = NSButton(title: ".*", target: nil, action: nil)
    private let matchPathButton = NSButton(title: "路径", target: nil, action: nil)
    private let filterPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private let settingsButton = NSButton(frame: .zero)

    // UI 控件：同步扫描横幅（启动/重建索引时清晰展示）
    private let syncBanner = NSView()
    private let syncSpinner = NSProgressIndicator()
    private let syncBannerLabel = NSTextField(labelWithString: "")
    private var syncBannerHeightConstraint: NSLayoutConstraint!

    // UI 控件：结果列表与状态栏
    private let tableView = ResultsTableView()
    private let scrollView = NSScrollView()
    private let statusLabel = NSTextField(labelWithString: "就绪")
    private let indexingSpinner = NSProgressIndicator()
    private let fdaWarningButton = NSButton(title: "未授予完全磁盘访问权限", target: nil, action: nil)

    private var rowContextMenu = NSMenu()
    private var headerContextMenu = NSMenu()
    private var searchDebounceItem: DispatchWorkItem?

    private let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    private let byteFormatter: ByteCountFormatter = {
        let bf = ByteCountFormatter()
        bf.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
        bf.countStyle = .file
        return bf
    }()

    init(
        fileIndex: FileIndex,
        onOpenSettings: @escaping () -> Void = {},
        onOpenFilterSettings: @escaping () -> Void = {},
        onUserActivity: @escaping () -> Void = {}
    ) {
        self.fileIndex = fileIndex
        self.onOpenSettings = onOpenSettings
        self.onOpenFilterSettings = onOpenFilterSettings
        self.onUserActivity = onUserActivity

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1140, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Anything"
        window.minSize = NSSize(width: 720, height: 400)
        window.setFrameAutosaveName("AnythingMainWindow")
        window.center()

        super.init(window: window)
        window.delegate = self

        setupUI()
        setupContextMenus()
        rebuildFilterPopUp()
        syncControlsFromActiveTab()
        rebuildTabBar()
        applySettingsChanges(triggerSearch: false)
        updateFDAWarning()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - 公开控制方法

    func showAndFocusSearch() {
        guard let window else { return }
        onUserActivity()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(searchField)
        if AppSettings.shared.selectAllOnFocus {
            searchField.currentEditor()?.selectAll(nil)
        }
        if pendingFSEventsRefresh {
            pendingFSEventsRefresh = false
            refreshSearch(immediate: false)
        }
    }

    func focusSearchField() {
        onUserActivity()
        window?.makeFirstResponder(searchField)
        if AppSettings.shared.selectAllOnFocus {
            searchField.currentEditor()?.selectAll(nil)
        }
    }

    func toggleWindowVisibility() {
        guard let window else { return }
        if window.isVisible && NSApp.isActive && window.isKeyWindow {
            window.orderOut(nil)
        } else {
            showAndFocusSearch()
        }
    }

    func createNewTab() {
        onUserActivity()
        let tab = SearchTabState()
        tabs.append(tab)
        switchToTab(at: tabs.count - 1)
        focusSearchField()
    }

    func closeActiveTabOrHideWindow() {
        if tabs.count > 1 {
            closeTab(at: activeTabIndex)
        } else {
            window?.orderOut(nil)
        }
    }

    func toggleMatchCaseFromMenu() {
        matchCaseButton.state = (matchCaseButton.state == .on) ? .off : .on
        matchCaseToggled()
    }

    func toggleRegexFromMenu() {
        regexButton.state = (regexButton.state == .on) ? .off : .on
        regexToggled()
    }

    func toggleMatchPathFromMenu() {
        matchPathButton.state = (matchPathButton.state == .on) ? .off : .on
        matchPathToggled()
    }

    /// 闲时节约内存：释放非活跃标签页持有的结果与快照缓存
    func releaseHiddenTabSnapshots() {
        for (idx, tab) in tabs.enumerated() where idx != activeTabIndex {
            tab.displayedIndices.removeAll(keepingCapacity: false)
            tab.snapshotDirs.removeAll(keepingCapacity: false)
            tab.snapshotEntries.removeAll(keepingCapacity: false)
            tab.lastExecutedQuery = nil
            tab.lastExecutedIndexVersion = 0
        }
    }

    /// 应用设置面板保存的即时变更（筛选器、行高密度、单击打开、搜索行为）
    func applySettingsChanges(triggerSearch: Bool = true) {
        let s = AppSettings.shared
        tableView.rowHeight = s.rowDensity.rowHeight
        if s.singleClickOpen {
            tableView.action = #selector(openSelectedItems)
            tableView.doubleAction = nil
        } else {
            tableView.action = nil
            tableView.doubleAction = #selector(openSelectedItems)
        }

        // 若当前选中的自定义筛选器已被删除，回退到「全部」
        let validIDs = Set(s.customFilters.map(\.id))
        for tab in tabs {
            if let cid = tab.customFilterID, !validIDs.contains(cid) {
                tab.customFilterID = nil
                tab.category = .all
            }
            tab.lastExecutedQuery = nil
        }
        rebuildFilterPopUp()
        syncFilterPopUpSelection()
        rebuildTabBar()
        if triggerSearch {
            refreshSearch(immediate: true)
        }
    }

    func refreshSearch(immediate: Bool = true) {
        searchDebounceItem?.cancel()
        fsEventsRefreshItem?.cancel()
        if immediate {
            runSearchAsync()
        } else {
            let delaySec = Double(AppSettings.shared.searchDebounceMs) / 1000.0
            if delaySec <= 0 {
                runSearchAsync()
                return
            }
            let item = DispatchWorkItem { [weak self] in
                self?.runSearchAsync()
            }
            searchDebounceItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delaySec, execute: item)
        }
    }

    /// FSEvents 后台增量更新后的节流刷新：不打断用户正在进行的搜索，且窗口隐藏时不空转
    func notifyIndexUpdatedFromFSEvents() {
        guard let window, window.isVisible else {
            pendingFSEventsRefresh = true
            return
        }
        if isIndexing || isSearching {
            pendingFSEventsRefresh = true
            return
        }
        fsEventsRefreshItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.isIndexing || self.isSearching {
                self.pendingFSEventsRefresh = true
                return
            }
            self.pendingFSEventsRefresh = false
            self.runSearchAsync()
        }
        fsEventsRefreshItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: item)
    }

    func setIndexingState(isIndexing: Bool, message: String = "") {
        self.isIndexing = isIndexing

        if isIndexing {
            syncBanner.isHidden = false
            syncBannerHeightConstraint.constant = 26
            syncSpinner.startAnimation(nil)
            syncBannerLabel.stringValue = message.isEmpty ? "正在同步磁盘文件…" : message
        } else {
            syncSpinner.stopAnimation(nil)
            syncBanner.isHidden = true
            syncBannerHeightConstraint.constant = 0
        }
    }

    func updateFDAWarning() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let granted = FDAChecker.hasFullDiskAccess()
            DispatchQueue.main.async {
                self?.fdaWarningButton.isHidden = granted
            }
        }
    }

    // MARK: - UI 搭建

    private func setupUI() {
        guard let contentView = window?.contentView else { return }

        // 0. 顶部搜索标签页栏
        tabBarContainer.translatesAutoresizingMaskIntoConstraints = false
        tabBarContainer.wantsLayer = true
        tabBarContainer.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        tabStackView.translatesAutoresizingMaskIntoConstraints = false
        tabStackView.orientation = .horizontal
        tabStackView.alignment = .centerY
        tabStackView.spacing = 4
        tabStackView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tabStackView.clipsToBounds = true

        newTabButton.translatesAutoresizingMaskIntoConstraints = false
        newTabButton.bezelStyle = .recessed
        newTabButton.isBordered = false
        newTabButton.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        newTabButton.toolTip = "新建搜索标签页 (⌘T)"
        newTabButton.target = self
        newTabButton.action = #selector(newTabClicked)

        tabBarContainer.addSubview(tabStackView)
        tabBarContainer.addSubview(newTabButton)

        let tabSeparator = NSBox()
        tabSeparator.boxType = .separator
        tabSeparator.translatesAutoresizingMaskIntoConstraints = false

        // 1. 顶部搜索栏
        let topBar = NSView()
        topBar.translatesAutoresizingMaskIntoConstraints = false

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholderString = "搜索文件…（空格 AND | OR ! NOT * ? 通配符）"
        searchField.font = NSFont.systemFont(ofSize: 13)
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.delegate = self

        configureTogglePill(matchCaseButton, toolTip: "区分大小写 (⌘⇧C)", action: #selector(matchCaseToggled))
        configureTogglePill(regexButton, toolTip: "使用正则表达式匹配 (⌘⇧R)", action: #selector(regexToggled))
        configureTogglePill(matchPathButton, toolTip: "同时匹配完整目录路径与文件名 (⌘⇧P)", action: #selector(matchPathToggled))

        filterPopUp.translatesAutoresizingMaskIntoConstraints = false
        filterPopUp.font = NSFont.systemFont(ofSize: 12)
        filterPopUp.target = self
        filterPopUp.action = #selector(filterChanged)

        settingsButton.translatesAutoresizingMaskIntoConstraints = false
        settingsButton.bezelStyle = .recessed
        settingsButton.showsBorderOnlyWhileMouseInside = true
        settingsButton.toolTip = "设置… (⌘,)"
        settingsButton.target = self
        settingsButton.action = #selector(openSettingsClicked)
        if #available(macOS 11.0, *), let gear = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "设置") {
            settingsButton.image = gear
            settingsButton.imagePosition = .imageOnly
        } else {
            settingsButton.title = "⚙"
            settingsButton.font = NSFont.systemFont(ofSize: 14)
        }

        topBar.addSubview(searchField)
        topBar.addSubview(matchCaseButton)
        topBar.addSubview(regexButton)
        topBar.addSubview(matchPathButton)
        topBar.addSubview(filterPopUp)
        topBar.addSubview(settingsButton)

        // 1.5 同步扫描状态横幅（扫描/启动同步时清晰展示）
        syncBanner.translatesAutoresizingMaskIntoConstraints = false
        syncBanner.wantsLayer = true
        syncBanner.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.10).cgColor
        syncBanner.isHidden = true

        syncSpinner.translatesAutoresizingMaskIntoConstraints = false
        syncSpinner.style = .spinning
        syncSpinner.controlSize = .small

        syncBannerLabel.translatesAutoresizingMaskIntoConstraints = false
        syncBannerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        syncBannerLabel.textColor = .controlAccentColor
        syncBannerLabel.maximumNumberOfLines = 1
        syncBannerLabel.usesSingleLineMode = true
        syncBannerLabel.lineBreakMode = .byTruncatingMiddle
        syncBannerLabel.cell?.truncatesLastVisibleLine = true
        syncBannerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        syncBannerLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        syncBanner.addSubview(syncSpinner)
        syncBanner.addSubview(syncBannerLabel)

        let topSeparator = NSBox()
        topSeparator.boxType = .separator
        topSeparator.translatesAutoresizingMaskIntoConstraints = false

        // 2. 中间 6 列高密度 NSTableView
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = true
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.rowHeight = AppSettings.shared.rowDensity.rowHeight
        tableView.intercellSpacing = NSSize(width: 6, height: 1)
        tableView.autosaveTableColumns = true
        tableView.autosaveName = "AnythingResultsColumns"
        tableView.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: false)
        tableView.target = self
        tableView.doubleAction = #selector(openSelectedItems)

        if #available(macOS 11.0, *) {
            tableView.style = .plain
        }

        tableView.onSpaceKey = { [weak self] in self?.toggleQuickLook() }
        tableView.onReturnKey = { [weak self] in self?.openSelectedItems() }
        tableView.onCopyPath = { [weak self] in self?.copyFullPaths() }
        tableView.onTrashSelection = { [weak self] in self?.moveSelectedToTrash() }

        let savedVisibility = AppSettings.shared.visibleColumns
        for spec in Self.columnSpecs {
            let column = NSTableColumn(identifier: spec.id)
            column.title = spec.title
            column.width = spec.width
            column.minWidth = spec.minWidth
            column.resizingMask = [.userResizingMask]
            column.headerCell.alignment = spec.alignment
            column.sortDescriptorPrototype = NSSortDescriptor(
                key: spec.id.rawValue,
                ascending: spec.id != ColumnID.mtime && spec.id != ColumnID.ctime && spec.id != ColumnID.size
            )
            if let isVisible = savedVisibility[spec.id.rawValue] {
                column.isHidden = !isVisible
            }
            tableView.addTableColumn(column)
        }

        scrollView.documentView = tableView

        // 底部分隔线
        let bottomSeparator = NSBox()
        bottomSeparator.boxType = .separator
        bottomSeparator.translatesAutoresizingMaskIntoConstraints = false

        // 3. 底部状态栏
        let statusBar = NSView()
        statusBar.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 1
        statusLabel.usesSingleLineMode = true
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.cell?.truncatesLastVisibleLine = true
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        indexingSpinner.translatesAutoresizingMaskIntoConstraints = false
        indexingSpinner.style = .spinning
        indexingSpinner.controlSize = .small
        indexingSpinner.isHidden = true

        fdaWarningButton.translatesAutoresizingMaskIntoConstraints = false
        fdaWarningButton.bezelStyle = .inline
        fdaWarningButton.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        fdaWarningButton.contentTintColor = .systemOrange
        fdaWarningButton.target = self
        fdaWarningButton.action = #selector(openFDASettings)
        fdaWarningButton.toolTip = "点击打开系统设置并授予完全磁盘访问权限，以索引全盘文件"

        statusBar.addSubview(indexingSpinner)
        statusBar.addSubview(statusLabel)
        statusBar.addSubview(fdaWarningButton)

        contentView.addSubview(tabBarContainer)
        contentView.addSubview(tabSeparator)
        contentView.addSubview(topBar)
        contentView.addSubview(syncBanner)
        contentView.addSubview(topSeparator)
        contentView.addSubview(scrollView)
        contentView.addSubview(bottomSeparator)
        contentView.addSubview(statusBar)

        syncBannerHeightConstraint = syncBanner.heightAnchor.constraint(equalToConstant: 0)

        NSLayoutConstraint.activate([
            tabBarContainer.topAnchor.constraint(equalTo: contentView.topAnchor),
            tabBarContainer.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            tabBarContainer.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            tabBarContainer.heightAnchor.constraint(equalToConstant: 28),

            tabStackView.leadingAnchor.constraint(equalTo: tabBarContainer.leadingAnchor, constant: 8),
            tabStackView.centerYAnchor.constraint(equalTo: tabBarContainer.centerYAnchor),
            tabStackView.trailingAnchor.constraint(lessThanOrEqualTo: newTabButton.leadingAnchor, constant: -6),

            newTabButton.trailingAnchor.constraint(equalTo: tabBarContainer.trailingAnchor, constant: -8),
            newTabButton.centerYAnchor.constraint(equalTo: tabBarContainer.centerYAnchor),
            newTabButton.widthAnchor.constraint(equalToConstant: 24),
            newTabButton.heightAnchor.constraint(equalToConstant: 22),

            tabSeparator.topAnchor.constraint(equalTo: tabBarContainer.bottomAnchor),
            tabSeparator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            tabSeparator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            topBar.topAnchor.constraint(equalTo: tabSeparator.bottomAnchor),
            topBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 40),

            searchField.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 10),
            searchField.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            matchCaseButton.leadingAnchor.constraint(equalTo: searchField.trailingAnchor, constant: 8),
            matchCaseButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            matchCaseButton.widthAnchor.constraint(equalToConstant: 32),

            regexButton.leadingAnchor.constraint(equalTo: matchCaseButton.trailingAnchor, constant: 4),
            regexButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            regexButton.widthAnchor.constraint(equalToConstant: 32),

            matchPathButton.leadingAnchor.constraint(equalTo: regexButton.trailingAnchor, constant: 4),
            matchPathButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            matchPathButton.widthAnchor.constraint(equalToConstant: 44),

            filterPopUp.leadingAnchor.constraint(equalTo: matchPathButton.trailingAnchor, constant: 8),
            filterPopUp.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            filterPopUp.widthAnchor.constraint(equalToConstant: 132),

            settingsButton.leadingAnchor.constraint(equalTo: filterPopUp.trailingAnchor, constant: 6),
            settingsButton.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -10),
            settingsButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 26),
            settingsButton.heightAnchor.constraint(equalToConstant: 24),

            syncBanner.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            syncBanner.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            syncBanner.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            syncBannerHeightConstraint,

            syncSpinner.leadingAnchor.constraint(equalTo: syncBanner.leadingAnchor, constant: 10),
            syncSpinner.centerYAnchor.constraint(equalTo: syncBanner.centerYAnchor),
            syncSpinner.widthAnchor.constraint(equalToConstant: 12),
            syncSpinner.heightAnchor.constraint(equalToConstant: 12),

            syncBannerLabel.leadingAnchor.constraint(equalTo: syncSpinner.trailingAnchor, constant: 8),
            syncBannerLabel.trailingAnchor.constraint(equalTo: syncBanner.trailingAnchor, constant: -10),
            syncBannerLabel.centerYAnchor.constraint(equalTo: syncBanner.centerYAnchor),

            topSeparator.topAnchor.constraint(equalTo: syncBanner.bottomAnchor),
            topSeparator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            topSeparator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: topSeparator.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomSeparator.topAnchor),

            bottomSeparator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            bottomSeparator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            bottomSeparator.bottomAnchor.constraint(equalTo: statusBar.topAnchor),

            statusBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 24),

            indexingSpinner.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor, constant: 10),
            indexingSpinner.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            indexingSpinner.widthAnchor.constraint(equalToConstant: 12),
            indexingSpinner.heightAnchor.constraint(equalToConstant: 12),

            statusLabel.leadingAnchor.constraint(equalTo: indexingSpinner.trailingAnchor, constant: 6),
            statusLabel.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: fdaWarningButton.leadingAnchor, constant: -10),

            fdaWarningButton.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor, constant: -10),
            fdaWarningButton.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor)
        ])
    }

    private func configureTogglePill(_ button: NSButton, toolTip: String, action: Selector) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setButtonType(.pushOnPushOff)
        button.bezelStyle = .recessed
        button.showsBorderOnlyWhileMouseInside = false
        button.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        button.toolTip = toolTip
        button.target = self
        button.action = action
    }

    private func setupContextMenus() {
        rowContextMenu.delegate = self
        tableView.menu = rowContextMenu

        headerContextMenu.delegate = self
        tableView.headerView?.menu = headerContextMenu
    }

    // MARK: - 标签页管理

    private func rebuildTabBar() {
        for view in tabStackView.arrangedSubviews {
            tabStackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let customFilters = AppSettings.shared.customFilters
        for (idx, tab) in tabs.enumerated() {
            let isSelected = (idx == activeTabIndex)
            let pill = NSView()
            pill.wantsLayer = true
            pill.layer?.cornerRadius = 5
            pill.layer?.backgroundColor = isSelected
                ? NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
                : NSColor.quaternaryLabelColor.withAlphaComponent(0.15).cgColor
            pill.translatesAutoresizingMaskIntoConstraints = false

            let titleBtn = NSButton(title: tab.displayTitle(customFilters: customFilters), target: self, action: #selector(tabSelected(_:)))
            titleBtn.tag = idx
            titleBtn.isBordered = false
            titleBtn.font = NSFont.systemFont(ofSize: 11.5, weight: isSelected ? .semibold : .regular)
            titleBtn.contentTintColor = isSelected ? .labelColor : .secondaryLabelColor
            titleBtn.translatesAutoresizingMaskIntoConstraints = false
            pill.addSubview(titleBtn)

            if tabs.count > 1 {
                let closeBtn = NSButton(title: "×", target: self, action: #selector(tabCloseClicked(_:)))
                closeBtn.tag = idx
                closeBtn.isBordered = false
                closeBtn.font = NSFont.systemFont(ofSize: 12, weight: .regular)
                closeBtn.contentTintColor = .secondaryLabelColor
                closeBtn.translatesAutoresizingMaskIntoConstraints = false
                pill.addSubview(closeBtn)

                NSLayoutConstraint.activate([
                    pill.heightAnchor.constraint(equalToConstant: 22),
                    titleBtn.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8),
                    titleBtn.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                    closeBtn.leadingAnchor.constraint(equalTo: titleBtn.trailingAnchor, constant: 4),
                    closeBtn.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -5),
                    closeBtn.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
                    closeBtn.widthAnchor.constraint(equalToConstant: 14)
                ])
            } else {
                NSLayoutConstraint.activate([
                    pill.heightAnchor.constraint(equalToConstant: 22),
                    titleBtn.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 10),
                    titleBtn.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -10),
                    titleBtn.centerYAnchor.constraint(equalTo: pill.centerYAnchor)
                ])
            }

            tabStackView.addArrangedSubview(pill)
        }
    }

    private func switchToTab(at index: Int) {
        guard index >= 0 && index < tabs.count else { return }
        activeTabIndex = index
        syncControlsFromActiveTab()
        rebuildTabBar()
        tableView.reloadData()
        updateStatusBar()
        refreshSearch(immediate: true)
    }

    private func closeTab(at index: Int) {
        guard tabs.count > 1, index >= 0 && index < tabs.count else { return }
        tabs.remove(at: index)
        if activeTabIndex >= tabs.count {
            activeTabIndex = tabs.count - 1
        } else if index < activeTabIndex {
            activeTabIndex -= 1
        }
        switchToTab(at: activeTabIndex)
    }

    private func syncControlsFromActiveTab() {
        let tab = activeTab
        searchField.stringValue = tab.queryText
        matchPathButton.state = tab.matchPath ? .on : .off
        matchCaseButton.state = tab.matchCase ? .on : .off
        regexButton.state = tab.useRegex ? .on : .off
        syncFilterPopUpSelection()
        updateSearchPlaceholder()
    }

    private func updateSearchPlaceholder() {
        if activeTab.useRegex {
            searchField.placeholderString = "正则表达式搜索…（如 ^Report_202[0-9]\\.pdf$）"
        } else {
            searchField.placeholderString = "搜索文件…（空格 AND | OR ! NOT * ? 通配符）"
        }
    }

    @objc private func newTabClicked() {
        createNewTab()
    }

    @objc private func tabSelected(_ sender: NSButton) {
        onUserActivity()
        switchToTab(at: sender.tag)
    }

    @objc private func tabCloseClicked(_ sender: NSButton) {
        onUserActivity()
        closeTab(at: sender.tag)
    }

    // MARK: - 筛选器下拉菜单（内置 + 自定义）

    private func rebuildFilterPopUp() {
        filterPopUp.removeAllItems()
        guard let menu = filterPopUp.menu else { return }

        for cat in FileCategory.allCases {
            let item = NSMenuItem(title: cat.title, action: nil, keyEquivalent: "")
            item.representedObject = cat
            menu.addItem(item)
        }

        let customs = AppSettings.shared.customFilters
        if !customs.isEmpty {
            menu.addItem(.separator())
            for cf in customs {
                let item = NSMenuItem(title: cf.name, action: nil, keyEquivalent: "")
                item.representedObject = cf.id
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        let manageItem = NSMenuItem(title: "管理自定义筛选器…", action: nil, keyEquivalent: "")
        manageItem.representedObject = "__manage_filters__"
        menu.addItem(manageItem)
    }

    private func syncFilterPopUpSelection() {
        guard let items = filterPopUp.menu?.items else { return }
        if let cid = activeTab.customFilterID {
            if let idx = items.firstIndex(where: { ($0.representedObject as? String) == cid }) {
                filterPopUp.selectItem(at: idx)
                return
            }
        }
        if let idx = items.firstIndex(where: { ($0.representedObject as? FileCategory) == activeTab.category }) {
            filterPopUp.selectItem(at: idx)
        } else {
            filterPopUp.selectItem(at: 0)
        }
    }

    // MARK: - 搜索执行

    private func runSearchAsync() {
        let tab = activeTab
        let tabID = tab.id
        let settings = AppSettings.shared

        tab.queryText = searchField.stringValue
        tab.matchPath = (matchPathButton.state == .on)
        tab.matchCase = (matchCaseButton.state == .on)
        tab.useRegex = (regexButton.state == .on)

        let activeCustomFilter: CustomFilter? = tab.customFilterID.flatMap { cid in
            settings.customFilters.first(where: { $0.id == cid })
        }

        let query = SearchEngine.SearchQuery(
            text: tab.queryText,
            matchPath: tab.matchPath,
            category: activeCustomFilter == nil ? tab.category : .all,
            sortColumn: tab.sortColumn,
            sortAscending: tab.sortAscending,
            matchCase: tab.matchCase,
            useRegex: tab.useRegex,
            customFilter: activeCustomFilter,
            foldersFirst: settings.foldersFirst,
            hideResultsWhenEmpty: settings.hideResultsWhenEmpty
        )
        let currentIndexVersion = fileIndex.version
        if query == tab.lastExecutedQuery && currentIndexVersion == tab.lastExecutedIndexVersion {
            return
        }
        tab.lastExecutedQuery = query
        tab.lastExecutedIndexVersion = currentIndexVersion
        rebuildTabBar()

        generationLock.lock()
        searchGeneration &+= 1
        let currentGen = searchGeneration
        generationLock.unlock()

        searchQueue.async { [weak self] in
            guard let self else { return }
            let isStillLatest: () -> Bool = {
                self.generationLock.lock()
                let latest = (self.searchGeneration == currentGen)
                self.generationLock.unlock()
                return latest
            }

            let result = self.searchEngine.execute(
                query: query,
                index: self.fileIndex,
                isCancelled: { !isStillLatest() },
                onProgress: { [weak self] scanned, total, matchedCount in
                    guard let self, isStillLatest(), scanned < total else { return }
                    let pct = total > 0 ? Int(Double(scanned) / Double(total) * 100.0) : 0
                    let msg = "正在搜索… \(scanned.formatted()) / \(total.formatted()) (\(pct)%) · 命中 \(matchedCount.formatted()) 项"
                    DispatchQueue.main.async {
                        guard isStillLatest(), self.activeTab.id == tabID else { return }
                        self.isSearching = true
                        self.searchProgressMessage = msg
                        if self.indexingSpinner.isHidden {
                            self.indexingSpinner.isHidden = false
                            self.indexingSpinner.startAnimation(nil)
                        }
                        self.updateStatusBar()
                    }
                },
                onPartialResult: { [weak self] partial in
                    guard let self, isStillLatest() else { return }
                    DispatchQueue.main.async {
                        guard isStillLatest(), self.activeTab.id == tabID else { return }
                        self.activeTab.snapshotDirs = partial.directories
                        self.activeTab.snapshotEntries = partial.entries
                        self.activeTab.displayedIndices = partial.matchedIndices
                        self.activeTab.regexError = partial.regexError
                        self.tableView.reloadData()
                        self.updateStatusBar()
                    }
                }
            )
            guard !result.cancelled else { return }

            DispatchQueue.main.async {
                guard isStillLatest(), self.activeTab.id == tabID else { return }

                self.isSearching = false
                self.searchProgressMessage = ""
                self.indexingSpinner.stopAnimation(nil)
                self.indexingSpinner.isHidden = true

                self.activeTab.snapshotDirs = result.directories
                self.activeTab.snapshotEntries = result.entries
                self.activeTab.displayedIndices = result.matchedIndices
                self.activeTab.regexError = result.regexError
                self.tableView.reloadData()
                self.updateStatusBar()

                if QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible {
                    QLPreviewPanel.shared().reloadData()
                }
            }
        }
    }

    private func updateStatusBar() {
        let total = fileIndex.count
        let matched = activeTab.displayedIndices.count
        let selectedCount = tableView.numberOfSelectedRows

        if let regexErr = activeTab.regexError {
            statusLabel.textColor = .systemOrange
            statusLabel.stringValue = regexErr
            return
        }
        statusLabel.textColor = .secondaryLabelColor

        if isSearching && !searchProgressMessage.isEmpty {
            statusLabel.stringValue = searchProgressMessage
            return
        }

        var parts: [String] = []
        if selectedCount > 0 {
            parts.append("已选 \(selectedCount.formatted()) / \(matched.formatted()) 个对象")
        } else {
            parts.append("\(matched.formatted()) 个对象")
        }
        if matched != total {
            parts.append("（总计 \(total.formatted())）")
        }
        statusLabel.stringValue = parts.joined(separator: " ")
    }

    // MARK: - 顶部控件动作

    @objc private func matchCaseToggled() {
        onUserActivity()
        let on = (matchCaseButton.state == .on)
        activeTab.matchCase = on
        AppSettings.shared.matchCase = on
        refreshSearch(immediate: true)
    }

    @objc private func regexToggled() {
        onUserActivity()
        let on = (regexButton.state == .on)
        activeTab.useRegex = on
        AppSettings.shared.useRegex = on
        updateSearchPlaceholder()
        refreshSearch(immediate: true)
    }

    @objc private func matchPathToggled() {
        onUserActivity()
        let on = (matchPathButton.state == .on)
        activeTab.matchPath = on
        AppSettings.shared.matchPath = on
        refreshSearch(immediate: true)
    }

    @objc private func filterChanged() {
        onUserActivity()
        guard let selected = filterPopUp.selectedItem else { return }
        if let token = selected.representedObject as? String {
            if token == "__manage_filters__" {
                syncFilterPopUpSelection()
                onOpenFilterSettings()
                return
            }
            activeTab.customFilterID = token
            activeTab.category = .all
        } else if let cat = selected.representedObject as? FileCategory {
            activeTab.customFilterID = nil
            activeTab.category = cat
        }
        rebuildTabBar()
        refreshSearch(immediate: true)
    }

    @objc private func openSettingsClicked() {
        onUserActivity()
        onOpenSettings()
    }

    @objc private func openFDASettings() {
        FDAChecker.openSystemSettings()
    }

    // MARK: - NSSearchFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        onUserActivity()
        // 中文/日文等输入法组字期间不触发重复搜索，等选词上屏后再搜
        if let editor = searchField.currentEditor() as? NSTextView, editor.hasMarkedText() {
            return
        }
        refreshSearch(immediate: false)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            if !activeTab.displayedIndices.isEmpty {
                window?.makeFirstResponder(tableView)
                if tableView.selectedRowIndexes.isEmpty {
                    tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                }
            }
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            refreshSearch(immediate: true)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if !searchField.stringValue.isEmpty {
                searchField.stringValue = ""
                refreshSearch(immediate: true)
            } else {
                window?.orderOut(nil)
            }
            return true
        }
        return false
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // 关闭窗口时隐藏到 Menu Bar 常驻，不退出应用
        sender.orderOut(nil)
        return false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        onUserActivity()
        updateFDAWarning()
    }

    // MARK: - NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int {
        activeTab.displayedIndices.count
    }

    /// 实现拖拽到其他应用（微信、VS Code、Finder、废纸篓等），行为与 Finder 一致
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard let path = fullPath(atRow: row) else { return nil }
        return URL(fileURLWithPath: path) as NSURL
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let descriptor = tableView.sortDescriptors.first,
              let key = descriptor.key,
              let col = SortColumn(rawValue: key) else {
            return
        }
        onUserActivity()
        activeTab.sortColumn = col
        activeTab.sortAscending = descriptor.ascending
        refreshSearch(immediate: true)
    }

    // MARK: - NSTableViewDelegate

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let tab = activeTab
        guard let columnID = tableColumn?.identifier,
              row >= 0 && row < tab.displayedIndices.count else {
            return nil
        }

        let entryIdx = tab.displayedIndices[row]
        guard entryIdx >= 0 && entryIdx < tab.snapshotEntries.count else { return nil }
        let entry = tab.snapshotEntries[entryIdx]

        if columnID == ColumnID.name {
            let cell = tableView.makeView(withIdentifier: columnID, owner: self) as? NSTableCellView
                ?? makeImageTextCell(identifier: columnID)
            let full = FileIndex.fullPath(for: entry, in: tab.snapshotDirs)
            cell.textField?.stringValue = entry.name
            cell.imageView?.image = MetadataCache.shared.icon(for: entry, fullPath: full)
            cell.toolTip = full
            return cell
        }

        let cell = tableView.makeView(withIdentifier: columnID, owner: self) as? NSTableCellView
            ?? makeTextCell(identifier: columnID, alignment: tableColumn?.headerCell.alignment ?? .left)

        switch columnID {
        case ColumnID.path:
            let dir = FileIndex.directoryPath(for: entry, in: tab.snapshotDirs)
            cell.textField?.stringValue = dir
            cell.textField?.textColor = .secondaryLabelColor
            cell.toolTip = dir
        case ColumnID.size:
            if entry.isDirectory {
                cell.textField?.stringValue = ""
            } else {
                cell.textField?.stringValue = byteFormatter.string(fromByteCount: entry.size)
            }
            cell.textField?.textColor = .labelColor
            cell.textField?.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        case ColumnID.type:
            let full = FileIndex.fullPath(for: entry, in: tab.snapshotDirs)
            cell.textField?.stringValue = MetadataCache.shared.localizedTypeDescription(for: entry, fullPath: full)
            cell.textField?.textColor = .secondaryLabelColor
        case ColumnID.mtime:
            cell.textField?.stringValue = entry.mtime > 0
                ? dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(entry.mtime)))
                : ""
            cell.textField?.textColor = .secondaryLabelColor
            cell.textField?.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        case ColumnID.ctime:
            cell.textField?.stringValue = entry.ctime > 0
                ? dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(entry.ctime)))
                : ""
            cell.textField?.textColor = .secondaryLabelColor
            cell.textField?.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        default:
            cell.textField?.stringValue = ""
        }

        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateStatusBar()
        if QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().reloadData()
        }
    }

    private func makeImageTextCell(identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = identifier

        let imageView = NSImageView()
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyDown

        let textField = NSTextField(labelWithString: "")
        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.font = NSFont.systemFont(ofSize: 12)
        textField.lineBreakMode = .byTruncatingMiddle

        cell.addSubview(imageView)
        cell.addSubview(textField)
        cell.imageView = imageView
        cell.textField = textField

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            imageView.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            imageView.widthAnchor.constraint(equalToConstant: 16),
            imageView.heightAnchor.constraint(equalToConstant: 16),

            textField.leadingAnchor.constraint(equalTo: imageView.trailingAnchor, constant: 5),
            textField.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            textField.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    private func makeTextCell(identifier: NSUserInterfaceItemIdentifier, alignment: NSTextAlignment) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = identifier

        let textField = NSTextField(labelWithString: "")
        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.font = NSFont.systemFont(ofSize: 12)
        textField.alignment = alignment
        textField.lineBreakMode = .byTruncatingMiddle

        cell.addSubview(textField)
        cell.textField = textField

        NSLayoutConstraint.activate([
            textField.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            textField.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            textField.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    // MARK: - NSMenuDelegate（表头右键显隐 + 文件原生右键菜单）

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if menu === headerContextMenu {
            let visibleCount = tableView.tableColumns.filter { !$0.isHidden }.count
            for spec in Self.columnSpecs {
                guard let column = tableView.tableColumn(withIdentifier: spec.id) else { continue }
                let item = NSMenuItem(
                    title: spec.title,
                    action: #selector(toggleColumnVisibility(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = spec.id.rawValue
                item.state = column.isHidden ? .off : .on
                if !column.isHidden && visibleCount <= 1 {
                    item.isEnabled = false
                }
                menu.addItem(item)
            }
            return
        }

        if menu === rowContextMenu {
            let targetRows = contextActionRows()
            guard !targetRows.isEmpty else { return }
            let urls = targetRows.compactMap { fullPath(atRow: $0) }.map { URL(fileURLWithPath: $0) }
            guard !urls.isEmpty else { return }

            let openItem = NSMenuItem(title: "打开", action: #selector(openContextItems), keyEquivalent: "")
            openItem.target = self
            menu.addItem(openItem)

            if let firstURL = urls.first {
                let openWithMenu = NSMenu()
                let apps = NSWorkspace.shared.urlsForApplications(toOpen: firstURL)
                    .sorted { $0.deletingPathExtension().lastPathComponent.localizedStandardCompare($1.deletingPathExtension().lastPathComponent) == .orderedAscending }

                let defaultApp = NSWorkspace.shared.urlForApplication(toOpen: firstURL)
                if !apps.isEmpty {
                    for appURL in apps {
                        let appName = appURL.deletingPathExtension().lastPathComponent
                        let isDefault = (appURL == defaultApp)
                        let title = isDefault ? "\(appName)（默认）" : appName
                        let appItem = NSMenuItem(
                            title: title,
                            action: #selector(openWithApp(_:)),
                            keyEquivalent: ""
                        )
                        appItem.target = self
                        appItem.representedObject = appURL
                        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
                        icon.size = NSSize(width: 16, height: 16)
                        appItem.image = icon
                        openWithMenu.addItem(appItem)
                    }
                } else {
                    let noneItem = NSMenuItem(title: "无关联应用", action: nil, keyEquivalent: "")
                    noneItem.isEnabled = false
                    openWithMenu.addItem(noneItem)
                }

                let openWithItem = NSMenuItem(title: "打开方式", action: nil, keyEquivalent: "")
                openWithItem.submenu = openWithMenu
                menu.addItem(openWithItem)
            }

            menu.addItem(.separator())

            let revealItem = NSMenuItem(title: "在 Finder 中显示", action: #selector(revealInFinder), keyEquivalent: "")
            revealItem.target = self
            menu.addItem(revealItem)

            let quickLookItem = NSMenuItem(title: "快速查看", action: #selector(toggleQuickLook), keyEquivalent: " ")
            quickLookItem.keyEquivalentModifierMask = []
            quickLookItem.target = self
            menu.addItem(quickLookItem)

            let getInfoItem = NSMenuItem(title: "显示简介", action: #selector(showGetInfo), keyEquivalent: "")
            getInfoItem.target = self
            menu.addItem(getInfoItem)

            menu.addItem(.separator())

            let shareItem = NSMenuItem(title: "共享…", action: #selector(shareSelectedItems(_:)), keyEquivalent: "")
            shareItem.target = self
            menu.addItem(shareItem)

            let copyPathTitle = urls.count > 1 ? "复制 \(urls.count) 个完整路径" : "复制完整路径"
            let copyPathItem = NSMenuItem(title: copyPathTitle, action: #selector(copyFullPaths), keyEquivalent: "")
            copyPathItem.target = self
            menu.addItem(copyPathItem)

            let copyDirItem = NSMenuItem(title: "复制所在目录路径", action: #selector(copyParentPaths), keyEquivalent: "")
            copyDirItem.target = self
            menu.addItem(copyDirItem)

            menu.addItem(.separator())

            let trashItem = NSMenuItem(title: "移到废纸篓", action: #selector(moveSelectedToTrash), keyEquivalent: "")
            trashItem.target = self
            menu.addItem(trashItem)
        }
    }

    @objc private func toggleColumnVisibility(_ sender: NSMenuItem) {
        guard let idStr = sender.representedObject as? String,
              let column = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(idStr)) else {
            return
        }
        column.isHidden.toggle()

        var map = AppSettings.shared.visibleColumns
        map[idStr] = !column.isHidden
        AppSettings.shared.visibleColumns = map
    }

    // MARK: - Finder 原生操作

    private func contextActionRows() -> [Int] {
        let clicked = tableView.clickedRow
        if clicked >= 0 {
            if tableView.selectedRowIndexes.contains(clicked) {
                return Array(tableView.selectedRowIndexes)
            }
            return [clicked]
        }
        return Array(tableView.selectedRowIndexes)
    }

    private func fullPath(atRow row: Int) -> String? {
        let tab = activeTab
        guard row >= 0 && row < tab.displayedIndices.count else { return nil }
        let entryIdx = tab.displayedIndices[row]
        guard entryIdx >= 0 && entryIdx < tab.snapshotEntries.count else { return nil }
        return FileIndex.fullPath(for: tab.snapshotEntries[entryIdx], in: tab.snapshotDirs)
    }

    private func selectedURLs(useContextRows: Bool = false) -> [URL] {
        let rows = useContextRows ? contextActionRows() : Array(tableView.selectedRowIndexes)
        return rows.compactMap { fullPath(atRow: $0) }.map { URL(fileURLWithPath: $0) }
    }

    @objc private func openSelectedItems() {
        let urls = selectedURLs(useContextRows: false)
        for url in urls {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openContextItems() {
        let urls = selectedURLs(useContextRows: true)
        for url in urls {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openWithApp(_ sender: NSMenuItem) {
        guard let appURL = sender.representedObject as? URL else { return }
        let urls = selectedURLs(useContextRows: true)
        guard !urls.isEmpty else { return }
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: config)
    }

    @objc private func revealInFinder() {
        let urls = selectedURLs(useContextRows: true)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    @objc private func showGetInfo() {
        let urls = selectedURLs(useContextRows: true)
        guard !urls.isEmpty else { return }
        for url in urls.prefix(5) {
            let escaped = url.path
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let source = """
            tell application "Finder"
                activate
                open information window of (POSIX file "\(escaped)" as alias)
            end tell
            """
            if let script = NSAppleScript(source: source) {
                var error: NSDictionary?
                script.executeAndReturnError(&error)
            }
        }
    }

    @objc private func shareSelectedItems(_ sender: NSMenuItem) {
        let urls = selectedURLs(useContextRows: true)
        guard !urls.isEmpty else { return }
        let picker = NSSharingServicePicker(items: urls)
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow : (tableView.selectedRow >= 0 ? tableView.selectedRow : 0)
        let rect = tableView.rect(ofRow: row)
        picker.show(relativeTo: rect, of: tableView, preferredEdge: .minY)
    }

    @objc private func copyFullPaths() {
        let urls = selectedURLs(useContextRows: true)
        guard !urls.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(urls.map(\.path).joined(separator: "\n"), forType: .string)
    }

    @objc private func copyParentPaths() {
        let urls = selectedURLs(useContextRows: true)
        guard !urls.isEmpty else { return }
        var seen = Set<String>()
        var dirs: [String] = []
        for url in urls {
            let dir = url.deletingLastPathComponent().path
            if seen.insert(dir).inserted {
                dirs.append(dir)
            }
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(dirs.joined(separator: "\n"), forType: .string)
    }

    @objc private func moveSelectedToTrash() {
        let urls = selectedURLs(useContextRows: true)
        guard !urls.isEmpty else { return }
        for url in urls {
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                fileIndex.removePath(url.path)
            } catch {
                let alert = NSAlert(error: error)
                alert.runModal()
            }
        }
        refreshSearch(immediate: true)
    }

    // MARK: - QLPreviewPanel（空格键快速查看）

    @objc func toggleQuickLook() {
        guard let panel = QLPreviewPanel.shared() else { return }
        if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible {
            panel.orderOut(nil)
        } else {
            panel.dataSource = self
            panel.delegate = self
            panel.makeKeyAndOrderFront(nil)
            panel.reloadData()
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        selectedURLs(useContextRows: false).count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        let urls = selectedURLs(useContextRows: false)
        guard index >= 0 && index < urls.count else { return nil }
        return urls[index] as NSURL
    }
}
