import AppKit
import FileRayCore

/// 4 标签页专业设置面板（常规 | 索引与排除 | 搜索与外观 | 自定义筛选器）
final class SettingsWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private let onSettingsSaved: (_ needsRescan: Bool) -> Void

    private let tabView = NSTabView()

    // 常规
    private let launchAtLoginCheckbox = NSButton(checkboxWithTitle: "开机自动启动 FileRay（LaunchAgent）", target: nil, action: nil)
    private let scanOnStartupCheckbox = NSButton(checkboxWithTitle: "每次启动自动同步扫描磁盘，避免索引未同步", target: nil, action: nil)
    private let startHiddenCheckbox = NSButton(checkboxWithTitle: "启动时静默隐藏到菜单栏", target: nil, action: nil)
    private let idleSaverCheckbox = NSButton(checkboxWithTitle: "闲时节约内存（窗口隐藏超时后自动释放搜索加速缓存）", target: nil, action: nil)
    private let idleMinutesPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private let fdaStatusLabel = NSTextField(labelWithString: "")
    private let folderPermissionsContainer = NSStackView()
    private let folderPermissionsListStack = NSStackView()
    private var protectedFoldersCache: [ProtectedFolder] = []
    private var folderStatesCache: [String: FolderAccessState] = [:]

    // 索引与排除
    private var includePaths: [String] = []
    private var excludePaths: [String] = []
    private let includeTable = NSTableView()
    private let excludeTable = NSTableView()
    private let excludedExtsField = NSTextField()
    private let indexAppBundlesCheckbox = NSButton(checkboxWithTitle: "索引 .app 应用程序包内部文件", target: nil, action: nil)
    private let indexHiddenCheckbox = NSButton(checkboxWithTitle: "索引隐藏文件与目录（以 . 开头）", target: nil, action: nil)

    // 搜索与外观
    private let foldersFirstCheckbox = NSButton(checkboxWithTitle: "排序时文件夹始终排在文件前面", target: nil, action: nil)
    private let hideEmptyCheckbox = NSButton(checkboxWithTitle: "搜索框为空时不显示结果（减少视觉干扰与渲染开销）", target: nil, action: nil)
    private let selectAllFocusCheckbox = NSButton(checkboxWithTitle: "唤起窗口或聚焦搜索框时自动全选文本", target: nil, action: nil)
    private let singleClickOpenCheckbox = NSButton(checkboxWithTitle: "单击结果行直接打开文件（关闭时为双击打开）", target: nil, action: nil)
    private let rowDensityPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private let debouncePopUp = NSPopUpButton(frame: .zero, pullsDown: false)

    // 自定义筛选器
    private var customFilters: [CustomFilter] = []
    private let filterTable = NSTableView()
    private let filterNameField = NSTextField()
    private let filterExtsField = NSTextField()
    private let filterExtraQueryField = NSTextField()
    private let filterFoldersOnlyCheckbox = NSButton(checkboxWithTitle: "仅匹配文件夹", target: nil, action: nil)

    // MCP 接口
    private let mcpEnabledCheckbox = NSButton(checkboxWithTitle: "启用本地 MCP 只读查询服务（Unix Socket 0600，供本机 AI Agent 毫秒级检索）", target: nil, action: nil)
    private let mcpHideSensitiveCheckbox = NSButton(checkboxWithTitle: "自动隐藏敏感路径与凭据文件（.ssh、钥匙串、.aws、.env、.pem 等）", target: nil, action: nil)
    private var mcpAllowedPaths: [String] = []
    private let mcpAllowedTable = NSTableView()
    private let mcpCopyFeedbackLabel = NSTextField(labelWithString: "")

    private let idleMinuteOptions = [5, 10, 15, 30, 60]
    private let debounceOptions = [0, 80, 150, 300]

    init(onSettingsSaved: @escaping (_ needsRescan: Bool) -> Void) {
        self.onSettingsSaved = onSettingsSaved

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 650, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "FileRay 设置"
        window.minSize = NSSize(width: 580, height: 520)
        window.center()

        super.init(window: window)
        setupUI()
        loadSettings()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showSettings(initialTabIndex: Int = 0) {
        loadSettings()
        if initialTabIndex >= 0 && initialTabIndex < tabView.numberOfTabViewItems {
            tabView.selectTabViewItem(at: initialTabIndex)
        }
        refreshFDAStatus()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func loadSettings() {
        let s = AppSettings.shared

        launchAtLoginCheckbox.state = (LaunchAtLoginManager.isEnabled || s.launchAtLogin) ? .on : .off
        scanOnStartupCheckbox.state = s.scanOnStartup ? .on : .off
        startHiddenCheckbox.state = s.startHiddenInMenuBar ? .on : .off
        idleSaverCheckbox.state = s.idleMemorySaverEnabled ? .on : .off
        if let idx = idleMinuteOptions.firstIndex(of: s.idleMemorySaverMinutes) {
            idleMinutesPopUp.selectItem(at: idx)
        } else {
            idleMinutesPopUp.selectItem(at: 1)
        }
        idleMinutesPopUp.isEnabled = (idleSaverCheckbox.state == .on)

        includePaths = s.includePaths
        excludePaths = s.excludePaths
        excludedExtsField.stringValue = s.excludedExtensions.joined(separator: ", ")
        indexAppBundlesCheckbox.state = s.indexAppBundleContents ? .on : .off
        indexHiddenCheckbox.state = s.indexHiddenFiles ? .on : .off
        includeTable.reloadData()
        excludeTable.reloadData()

        foldersFirstCheckbox.state = s.foldersFirst ? .on : .off
        hideEmptyCheckbox.state = s.hideResultsWhenEmpty ? .on : .off
        selectAllFocusCheckbox.state = s.selectAllOnFocus ? .on : .off
        singleClickOpenCheckbox.state = s.singleClickOpen ? .on : .off
        rowDensityPopUp.selectItem(at: s.rowDensity.rawValue)
        if let dIdx = debounceOptions.firstIndex(of: s.searchDebounceMs) {
            debouncePopUp.selectItem(at: dIdx)
        } else {
            debouncePopUp.selectItem(at: 2)
        }

        customFilters = s.customFilters
        filterTable.reloadData()
        if !customFilters.isEmpty {
            filterTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            populateFilterEditor(at: 0)
        } else {
            clearFilterEditor()
        }

        mcpEnabledCheckbox.state = s.mcpEnabled ? .on : .off
        mcpHideSensitiveCheckbox.state = s.mcpHideSensitivePaths ? .on : .off
        mcpAllowedPaths = s.mcpAllowedPaths
        mcpAllowedTable.reloadData()
        mcpCopyFeedbackLabel.stringValue = ""
    }

    func refreshPermissionsIfVisible() {
        guard window?.isVisible == true else { return }
        refreshFDAStatus()
    }

    private func refreshFDAStatus() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let granted = FDAChecker.hasFullDiskAccess()
            let folders = FDAChecker.protectedFolders
            var states: [String: FolderAccessState] = [:]
            if !granted {
                for folder in folders {
                    states[folder.id] = FDAChecker.folderAccessState(for: folder, hasFullDiskAccess: false)
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.protectedFoldersCache = folders
                self.folderStatesCache = states
                if granted {
                    self.fdaStatusLabel.stringValue = "状态：已授予完全磁盘访问权限（已覆盖所有受保护目录）"
                    self.fdaStatusLabel.textColor = .systemGreen
                    self.folderPermissionsContainer.isHidden = true
                } else {
                    self.fdaStatusLabel.stringValue = "状态：未授予（开启后可一次性覆盖下方所有目录，避免多次弹窗）"
                    self.fdaStatusLabel.textColor = .systemOrange
                    self.folderPermissionsContainer.isHidden = false
                    self.rebuildFolderPermissionRows()
                }
            }
        }
    }

    private func rebuildFolderPermissionRows() {
        for view in folderPermissionsListStack.arrangedSubviews {
            folderPermissionsListStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let visibleFolders = protectedFoldersCache.filter { folderStatesCache[$0.id] != .notPresent }
        for (idx, folder) in visibleFolders.enumerated() {
            let state = folderStatesCache[folder.id] ?? .notDetermined

            let nameLabel = NSTextField(labelWithString: folder.displayName)
            nameLabel.font = NSFont.systemFont(ofSize: 12)
            nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let stateLabel = NSTextField(labelWithString: "")
            stateLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            stateLabel.alignment = .right

            let actionTitle: String
            switch state {
            case .granted:
                stateLabel.stringValue = "已授权"
                stateLabel.textColor = .systemGreen
                actionTitle = "管理 / 禁用…"
            case .denied:
                stateLabel.stringValue = "已拒绝"
                stateLabel.textColor = .systemOrange
                actionTitle = "重新授权…"
            case .notDetermined:
                stateLabel.stringValue = "未请求"
                stateLabel.textColor = .secondaryLabelColor
                actionTitle = "请求授权"
            case .notPresent:
                continue
            }

            let actionButton = NSButton(title: actionTitle, target: self, action: #selector(handleFolderPermissionAction(_:)))
            actionButton.bezelStyle = .rounded
            actionButton.controlSize = .small
            actionButton.font = NSFont.systemFont(ofSize: 11.5)
            actionButton.tag = idx
            actionButton.identifier = NSUserInterfaceItemIdentifier(folder.id)

            let row = NSStackView(views: [nameLabel, NSView(), stateLabel, actionButton])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 10
            row.translatesAutoresizingMaskIntoConstraints = false

            folderPermissionsListStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: folderPermissionsListStack.widthAnchor).isActive = true
        }
    }

    // MARK: - UI 搭建

    private func setupUI() {
        guard let contentView = window?.contentView else { return }

        tabView.translatesAutoresizingMaskIntoConstraints = false
        tabView.addTabViewItem(makeTabItem(id: "general", label: "常规", view: makeGeneralTab()))
        tabView.addTabViewItem(makeTabItem(id: "index", label: "索引与排除", view: makeIndexTab()))
        tabView.addTabViewItem(makeTabItem(id: "search", label: "搜索与外观", view: makeSearchAppearanceTab()))
        tabView.addTabViewItem(makeTabItem(id: "filters", label: "自定义筛选器", view: makeCustomFiltersTab()))
        tabView.addTabViewItem(makeTabItem(id: "mcp", label: "MCP 接口", view: makeMCPTab()))

        let resetBtn = NSButton(title: "恢复默认", target: self, action: #selector(resetDefaults))
        resetBtn.bezelStyle = .rounded

        let cancelBtn = NSButton(title: "取消", target: self, action: #selector(closeSettings))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.keyEquivalent = "\u{1b}"

        let saveBtn = NSButton(title: "保存并应用", target: self, action: #selector(saveSettings))
        saveBtn.bezelStyle = .rounded
        saveBtn.keyEquivalent = "\r"

        let bottomRow = NSStackView(views: [resetBtn, NSView(), cancelBtn, saveBtn])
        bottomRow.orientation = .horizontal
        bottomRow.spacing = 8
        bottomRow.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(tabView)
        contentView.addSubview(bottomRow)

        NSLayoutConstraint.activate([
            tabView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            tabView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            tabView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
            tabView.bottomAnchor.constraint(equalTo: bottomRow.topAnchor, constant: -12),

            bottomRow.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            bottomRow.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            bottomRow.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -14)
        ])
    }

    private func makeTabItem(id: String, label: String, view: NSView) -> NSTabViewItem {
        let item = NSTabViewItem(identifier: id)
        item.label = label
        item.view = view
        return item
    }

    private func makeGeneralTab() -> NSView {
        let container = NSView()

        let startupHeader = makeSectionHeader("启动与同步")
        launchAtLoginCheckbox.font = NSFont.systemFont(ofSize: 12.5)
        scanOnStartupCheckbox.font = NSFont.systemFont(ofSize: 12.5)
        startHiddenCheckbox.font = NSFont.systemFont(ofSize: 12.5)

        let memoryHeader = makeSectionHeader("内存优化")
        idleSaverCheckbox.font = NSFont.systemFont(ofSize: 12.5)
        idleSaverCheckbox.target = self
        idleSaverCheckbox.action = #selector(idleSaverToggled)

        let idleTimeLabel = NSTextField(labelWithString: "闲置触发时间：")
        idleTimeLabel.font = NSFont.systemFont(ofSize: 12)
        idleMinutesPopUp.removeAllItems()
        for m in idleMinuteOptions {
            idleMinutesPopUp.addItem(withTitle: "\(m) 分钟")
        }
        let idleRow = NSStackView(views: [idleTimeLabel, idleMinutesPopUp, NSView()])
        idleRow.orientation = .horizontal
        idleRow.alignment = .centerY

        let idleHint = NSTextField(wrappingLabelWithString: "窗口最小化到菜单栏并超过设定时长后，自动释放搜索加速字节池与图标缓存；再次唤起或搜索时将在数毫秒内按需重建。")
        idleHint.font = NSFont.systemFont(ofSize: 11)
        idleHint.textColor = .secondaryLabelColor

        let fdaHeader = makeSectionHeader("磁盘访问权限")
        fdaStatusLabel.font = NSFont.systemFont(ofSize: 12)
        fdaStatusLabel.lineBreakMode = .byTruncatingTail
        let refreshPermButton = NSButton(title: "刷新状态", target: self, action: #selector(refreshPermissionsClicked))
        refreshPermButton.bezelStyle = .rounded
        let openFDAButton = NSButton(title: "完全磁盘访问设置…", target: self, action: #selector(openFDASettings))
        openFDAButton.bezelStyle = .rounded
        let fdaRow = NSStackView(views: [fdaStatusLabel, NSView(), refreshPermButton, openFDAButton])
        fdaRow.orientation = .horizontal
        fdaRow.alignment = .centerY
        fdaRow.spacing = 8

        // 未授予完全磁盘访问权限时，展示单目录权限状态与快捷授权/禁用入口
        let folderSubHeader = NSTextField(labelWithString: "单目录访问权限（未开启完全磁盘访问时生效）")
        folderSubHeader.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        folderSubHeader.textColor = .secondaryLabelColor
        let openFilesFoldersButton = NSButton(title: "文件与文件夹设置…", target: self, action: #selector(openFilesAndFoldersSettings))
        openFilesFoldersButton.bezelStyle = .rounded
        openFilesFoldersButton.controlSize = .small
        let folderHeaderRow = NSStackView(views: [folderSubHeader, NSView(), openFilesFoldersButton])
        folderHeaderRow.orientation = .horizontal
        folderHeaderRow.alignment = .centerY

        folderPermissionsListStack.orientation = .vertical
        folderPermissionsListStack.alignment = .leading
        folderPermissionsListStack.spacing = 6
        folderPermissionsListStack.translatesAutoresizingMaskIntoConstraints = false

        let folderBox = NSBox()
        folderBox.boxType = .custom
        folderBox.cornerRadius = 6
        folderBox.borderWidth = 1
        folderBox.borderColor = .separatorColor
        folderBox.fillColor = NSColor.controlBackgroundColor.withAlphaComponent(0.5)
        folderBox.contentViewMargins = NSSize(width: 10, height: 8)
        folderBox.contentView?.addSubview(folderPermissionsListStack)
        folderBox.translatesAutoresizingMaskIntoConstraints = false
        if let boxContent = folderBox.contentView {
            NSLayoutConstraint.activate([
                folderPermissionsListStack.topAnchor.constraint(equalTo: boxContent.topAnchor),
                folderPermissionsListStack.leadingAnchor.constraint(equalTo: boxContent.leadingAnchor),
                folderPermissionsListStack.trailingAnchor.constraint(equalTo: boxContent.trailingAnchor),
                folderPermissionsListStack.bottomAnchor.constraint(equalTo: boxContent.bottomAnchor)
            ])
        }

        let folderHint = NSTextField(wrappingLabelWithString: "提示：已授权或已拒绝的目录可通过「系统设置 → 隐私与安全性」随时重新开启或关闭禁用；修改后返回本窗口会自动刷新状态。")
        folderHint.font = NSFont.systemFont(ofSize: 11)
        folderHint.textColor = .secondaryLabelColor

        folderPermissionsContainer.orientation = .vertical
        folderPermissionsContainer.alignment = .leading
        folderPermissionsContainer.spacing = 6
        folderPermissionsContainer.translatesAutoresizingMaskIntoConstraints = false
        folderPermissionsContainer.addArrangedSubview(folderHeaderRow)
        folderPermissionsContainer.addArrangedSubview(folderBox)
        folderPermissionsContainer.addArrangedSubview(folderHint)
        folderPermissionsContainer.isHidden = true

        let stack = NSStackView(views: [
            startupHeader,
            launchAtLoginCheckbox,
            scanOnStartupCheckbox,
            startHiddenCheckbox,
            makeSeparator(),
            memoryHeader,
            idleSaverCheckbox,
            idleRow,
            idleHint,
            makeSeparator(),
            fdaHeader,
            fdaRow,
            folderPermissionsContainer,
            NSView()
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            fdaRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            idleRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            idleHint.widthAnchor.constraint(equalTo: stack.widthAnchor),
            folderPermissionsContainer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            folderHeaderRow.widthAnchor.constraint(equalTo: folderPermissionsContainer.widthAnchor),
            folderBox.widthAnchor.constraint(equalTo: folderPermissionsContainer.widthAnchor),
            folderHint.widthAnchor.constraint(equalTo: folderPermissionsContainer.widthAnchor)
        ])
        return container
    }

    private func makeIndexTab() -> NSView {
        let container = NSView()

        let includeLabel = makeSectionHeader("包含目录（白名单）")
        let includeScroll = makePathTableScrollView(tableView: includeTable, identifier: "include")
        let addIncludeBtn = NSButton(title: "+", target: self, action: #selector(addIncludePath))
        let removeIncludeBtn = NSButton(title: "−", target: self, action: #selector(removeIncludePath))
        let includeBtnRow = NSStackView(views: [addIncludeBtn, removeIncludeBtn, NSView()])
        includeBtnRow.spacing = 4

        let excludeLabel = makeSectionHeader("排除目录（黑名单）")
        let excludeScroll = makePathTableScrollView(tableView: excludeTable, identifier: "exclude")
        let addExcludeBtn = NSButton(title: "+", target: self, action: #selector(addExcludePath))
        let removeExcludeBtn = NSButton(title: "−", target: self, action: #selector(removeExcludePath))
        let excludeBtnRow = NSStackView(views: [addExcludeBtn, removeExcludeBtn, NSView()])
        excludeBtnRow.spacing = 4

        let extLabel = NSTextField(labelWithString: "排除扩展名（逗号分隔，如 tmp, part, crdownload）：")
        extLabel.font = NSFont.systemFont(ofSize: 12)
        excludedExtsField.placeholderString = "例如：tmp, part, log"
        excludedExtsField.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

        indexAppBundlesCheckbox.font = NSFont.systemFont(ofSize: 12)
        indexHiddenCheckbox.font = NSFont.systemFont(ofSize: 12)

        let stack = NSStackView(views: [
            includeLabel,
            includeScroll,
            includeBtnRow,
            excludeLabel,
            excludeScroll,
            excludeBtnRow,
            extLabel,
            excludedExtsField,
            indexAppBundlesCheckbox,
            indexHiddenCheckbox
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            includeScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            includeScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 90),
            excludeScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            excludeScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 105),
            excludedExtsField.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        return container
    }

    private func makeSearchAppearanceTab() -> NSView {
        let container = NSView()

        let searchHeader = makeSectionHeader("搜索行为（Everything 习惯）")
        foldersFirstCheckbox.font = NSFont.systemFont(ofSize: 12.5)
        hideEmptyCheckbox.font = NSFont.systemFont(ofSize: 12.5)
        selectAllFocusCheckbox.font = NSFont.systemFont(ofSize: 12.5)
        singleClickOpenCheckbox.font = NSFont.systemFont(ofSize: 12.5)

        let debounceLabel = NSTextField(labelWithString: "输入搜索防抖延迟：")
        debounceLabel.font = NSFont.systemFont(ofSize: 12)
        debouncePopUp.removeAllItems()
        debouncePopUp.addItem(withTitle: "实时（0 ms）")
        debouncePopUp.addItem(withTitle: "极快（80 ms）")
        debouncePopUp.addItem(withTitle: "标准（150 ms）")
        debouncePopUp.addItem(withTitle: "稳健（300 ms）")
        let debounceRow = NSStackView(views: [debounceLabel, debouncePopUp, NSView()])
        debounceRow.orientation = .horizontal
        debounceRow.alignment = .centerY

        let uiHeader = makeSectionHeader("列表外观")
        let densityLabel = NSTextField(labelWithString: "结果列表行高密度：")
        densityLabel.font = NSFont.systemFont(ofSize: 12)
        rowDensityPopUp.removeAllItems()
        for d in RowDensity.allCases {
            rowDensityPopUp.addItem(withTitle: d.title)
        }
        let densityRow = NSStackView(views: [densityLabel, rowDensityPopUp, NSView()])
        densityRow.orientation = .horizontal
        densityRow.alignment = .centerY

        let shortcutHint = NSTextField(wrappingLabelWithString: "常用快捷键：⌥Space 全局唤起 · ⌘T 新建标签页 · ⌘W 关闭标签页 · ⌘⇧C 区分大小写 · ⌘⇧R 正则表达式 · ⌘⇧P 匹配路径 · 空格 快速查看")
        shortcutHint.font = NSFont.systemFont(ofSize: 11)
        shortcutHint.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [
            searchHeader,
            foldersFirstCheckbox,
            hideEmptyCheckbox,
            selectAllFocusCheckbox,
            singleClickOpenCheckbox,
            debounceRow,
            makeSeparator(),
            uiHeader,
            densityRow,
            makeSeparator(),
            shortcutHint,
            NSView()
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            debounceRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            densityRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            shortcutHint.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        return container
    }

    private func makeCustomFiltersTab() -> NSView {
        let container = NSView()

        let listLabel = makeSectionHeader("自定义筛选器列表")
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("filterName"))
        col.title = "名称"
        col.resizingMask = .autoresizingMask
        filterTable.addTableColumn(col)
        filterTable.headerView = nil
        filterTable.dataSource = self
        filterTable.delegate = self
        filterTable.rowHeight = 22
        filterTable.usesAlternatingRowBackgroundColors = true

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = filterTable
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let addBtn = NSButton(title: "新建", target: self, action: #selector(addCustomFilter))
        let delBtn = NSButton(title: "删除", target: self, action: #selector(removeCustomFilter))
        let leftBtns = NSStackView(views: [addBtn, delBtn, NSView()])
        leftBtns.orientation = .horizontal
        leftBtns.spacing = 6

        let leftStack = NSStackView(views: [listLabel, scroll, leftBtns])
        leftStack.orientation = .vertical
        leftStack.alignment = .leading
        leftStack.spacing = 8

        let editHeader = makeSectionHeader("编辑选中筛选器")
        let nameLabel = NSTextField(labelWithString: "筛选器名称：")
        nameLabel.font = NSFont.systemFont(ofSize: 12)
        filterNameField.placeholderString = "例如：设计稿 / 源码"
        filterNameField.target = self
        filterNameField.action = #selector(commitFilterEdit)

        let extsLabel = NSTextField(labelWithString: "限定扩展名（逗号分隔，留空不限）：")
        extsLabel.font = NSFont.systemFont(ofSize: 12)
        filterExtsField.placeholderString = "例如：fig, sketch, psd, ai, svg"
        filterExtsField.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)

        let extraLabel = NSTextField(labelWithString: "附加搜索语法（与用户输入 AND 组合）：")
        extraLabel.font = NSFont.systemFont(ofSize: 12)
        filterExtraQueryField.placeholderString = "例如：!node_modules !.build"
        filterExtraQueryField.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)

        filterFoldersOnlyCheckbox.font = NSFont.systemFont(ofSize: 12)

        let applyFilterBtn = NSButton(title: "更新当前筛选器", target: self, action: #selector(commitFilterEdit))
        applyFilterBtn.bezelStyle = .rounded

        let rightStack = NSStackView(views: [
            editHeader,
            nameLabel,
            filterNameField,
            extsLabel,
            filterExtsField,
            extraLabel,
            filterExtraQueryField,
            filterFoldersOnlyCheckbox,
            applyFilterBtn,
            NSView()
        ])
        rightStack.orientation = .vertical
        rightStack.alignment = .leading
        rightStack.spacing = 8

        let splitStack = NSStackView(views: [leftStack, rightStack])
        splitStack.orientation = .horizontal
        splitStack.alignment = .top
        splitStack.spacing = 16
        splitStack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(splitStack)

        NSLayoutConstraint.activate([
            splitStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            splitStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            splitStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            splitStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14),

            leftStack.widthAnchor.constraint(equalToConstant: 200),
            leftStack.heightAnchor.constraint(equalTo: splitStack.heightAnchor),
            scroll.widthAnchor.constraint(equalTo: leftStack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 280),

            rightStack.heightAnchor.constraint(equalTo: splitStack.heightAnchor),
            filterNameField.widthAnchor.constraint(equalTo: rightStack.widthAnchor),
            filterExtsField.widthAnchor.constraint(equalTo: rightStack.widthAnchor),
            filterExtraQueryField.widthAnchor.constraint(equalTo: rightStack.widthAnchor)
        ])
        return container
    }

    private func makeMCPTab() -> NSView {
        let container = NSView()

        let serviceHeader = makeSectionHeader("本地 MCP 服务（Model Context Protocol）")
        mcpEnabledCheckbox.font = NSFont.systemFont(ofSize: 12.5)
        mcpHideSensitiveCheckbox.font = NSFont.systemFont(ofSize: 12.5)

        let scopeHeader = makeSectionHeader("允许 Agent 访问的目录白名单（留空则允许所有已索引目录）")
        let allowedScroll = makePathTableScrollView(tableView: mcpAllowedTable, identifier: "mcpAllowed")
        let addBtn = NSButton(title: "+", target: self, action: #selector(addMCPAllowedPath))
        let removeBtn = NSButton(title: "−", target: self, action: #selector(removeMCPAllowedPath))
        let btnRow = NSStackView(views: [addBtn, removeBtn, NSView()])
        btnRow.spacing = 4

        let clientHeader = makeSectionHeader("客户端接入（Claude Desktop / Cursor / 其他 MCP 客户端）")
        let execPath = Bundle.main.executablePath ?? "/Applications/FileRay.app/Contents/MacOS/FileRay"
        let cmdHint = NSTextField(wrappingLabelWithString: "启动命令：\(execPath) --mcp\n本机 Socket：\(LocalIPCServer.defaultSocketPath)（仅当前用户 0600 权限，严格只读）")
        cmdHint.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        cmdHint.textColor = .secondaryLabelColor

        let copyBtn = NSButton(title: "复制 MCP 配置 JSON", target: self, action: #selector(copyMCPConfigJSON))
        copyBtn.bezelStyle = .rounded
        mcpCopyFeedbackLabel.font = NSFont.systemFont(ofSize: 11.5)
        mcpCopyFeedbackLabel.textColor = .systemGreen
        let copyRow = NSStackView(views: [copyBtn, mcpCopyFeedbackLabel, NSView()])
        copyRow.orientation = .horizontal
        copyRow.alignment = .centerY
        copyRow.spacing = 10

        let stack = NSStackView(views: [
            serviceHeader,
            mcpEnabledCheckbox,
            mcpHideSensitiveCheckbox,
            makeSeparator(),
            scopeHeader,
            allowedScroll,
            btnRow,
            makeSeparator(),
            clientHeader,
            cmdHint,
            copyRow,
            NSView()
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14),
            allowedScroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            allowedScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 110),
            cmdHint.widthAnchor.constraint(equalTo: stack.widthAnchor),
            copyRow.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        return container
    }

    private func makeSectionHeader(_ title: String) -> NSTextField {
        let lbl = NSTextField(labelWithString: title)
        lbl.font = NSFont.boldSystemFont(ofSize: 13)
        return lbl
    }

    private func makePathTableScrollView(tableView: NSTableView, identifier: String) -> NSScrollView {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
        col.title = "路径"
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = 20
        tableView.usesAlternatingRowBackgroundColors = true

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = tableView
        scroll.translatesAutoresizingMaskIntoConstraints = false
        return scroll
    }

    private func makeSeparator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === includeTable { return includePaths.count }
        if tableView === excludeTable { return excludePaths.count }
        if tableView === mcpAllowedTable { return mcpAllowedPaths.count }
        return customFilters.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("settingsCell")
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? {
            let c = NSTableCellView()
            c.identifier = id
            let tf = NSTextField(labelWithString: "")
            tf.lineBreakMode = .byTruncatingMiddle
            tf.translatesAutoresizingMaskIntoConstraints = false
            c.addSubview(tf)
            c.textField = tf
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 6),
                tf.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -6),
                tf.centerYAnchor.constraint(equalTo: c.centerYAnchor)
            ])
            return c
        }()

        if tableView === includeTable {
            cell.textField?.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
            cell.textField?.stringValue = includePaths[row]
        } else if tableView === excludeTable {
            cell.textField?.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
            cell.textField?.stringValue = excludePaths[row]
        } else if tableView === mcpAllowedTable {
            cell.textField?.font = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
            cell.textField?.stringValue = mcpAllowedPaths[row]
        } else {
            cell.textField?.font = NSFont.systemFont(ofSize: 12)
            cell.textField?.stringValue = customFilters[row].name
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let tv = notification.object as? NSTableView, tv === filterTable else { return }
        let row = filterTable.selectedRow
        if row >= 0 && row < customFilters.count {
            populateFilterEditor(at: row)
        } else {
            clearFilterEditor()
        }
    }

    private func populateFilterEditor(at row: Int) {
        let f = customFilters[row]
        filterNameField.stringValue = f.name
        filterExtsField.stringValue = f.extensions.joined(separator: ", ")
        filterExtraQueryField.stringValue = f.extraQuery
        filterFoldersOnlyCheckbox.state = f.foldersOnly ? .on : .off
        setFilterEditorEnabled(true)
    }

    private func clearFilterEditor() {
        filterNameField.stringValue = ""
        filterExtsField.stringValue = ""
        filterExtraQueryField.stringValue = ""
        filterFoldersOnlyCheckbox.state = .off
        setFilterEditorEnabled(false)
    }

    private func setFilterEditorEnabled(_ enabled: Bool) {
        filterNameField.isEnabled = enabled
        filterExtsField.isEnabled = enabled
        filterExtraQueryField.isEnabled = enabled
        filterFoldersOnlyCheckbox.isEnabled = enabled
    }

    // MARK: - 操作

    @objc private func idleSaverToggled() {
        idleMinutesPopUp.isEnabled = (idleSaverCheckbox.state == .on)
    }

    @objc private func openFDASettings() {
        FDAChecker.openSystemSettings()
    }

    @objc private func openFilesAndFoldersSettings() {
        FDAChecker.openFilesAndFoldersSettings()
    }

    @objc private func refreshPermissionsClicked() {
        refreshFDAStatus()
    }

    @objc private func handleFolderPermissionAction(_ sender: NSButton) {
        guard let folderID = sender.identifier?.rawValue,
              let folder = protectedFoldersCache.first(where: { $0.id == folderID }) else {
            return
        }
        let state = folderStatesCache[folder.id] ?? .notDetermined
        switch state {
        case .notDetermined:
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                _ = FDAChecker.requestFolderAccess(folder)
                DispatchQueue.main.async {
                    self?.refreshFDAStatus()
                }
            }
        case .granted, .denied:
            FDAChecker.openSettings(for: folder)
        case .notPresent:
            break
        }
    }

    private func chooseFolder(completion: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            completion(url.path)
        }
    }

    @objc private func addIncludePath() {
        chooseFolder { [weak self] path in
            guard let self else { return }
            if !self.includePaths.contains(path) {
                self.includePaths.append(path)
                self.includeTable.reloadData()
            }
        }
    }

    @objc private func removeIncludePath() {
        let row = includeTable.selectedRow
        guard row >= 0 && row < includePaths.count else { return }
        includePaths.remove(at: row)
        includeTable.reloadData()
    }

    @objc private func addExcludePath() {
        chooseFolder { [weak self] path in
            guard let self else { return }
            if !self.excludePaths.contains(path) {
                self.excludePaths.append(path)
                self.excludeTable.reloadData()
            }
        }
    }

    @objc private func removeExcludePath() {
        let row = excludeTable.selectedRow
        guard row >= 0 && row < excludePaths.count else { return }
        excludePaths.remove(at: row)
        excludeTable.reloadData()
    }

    @objc private func addCustomFilter() {
        commitFilterEdit()
        let newFilter = CustomFilter(name: "新筛选器 \(customFilters.count + 1)")
        customFilters.append(newFilter)
        let newRow = customFilters.count - 1
        filterTable.reloadData()
        filterTable.selectRowIndexes(IndexSet(integer: newRow), byExtendingSelection: false)
        populateFilterEditor(at: newRow)
        window?.makeFirstResponder(filterNameField)
    }

    @objc private func removeCustomFilter() {
        let row = filterTable.selectedRow
        guard row >= 0 && row < customFilters.count else { return }
        customFilters.remove(at: row)
        filterTable.reloadData()
        if !customFilters.isEmpty {
            let nextRow = min(row, customFilters.count - 1)
            filterTable.selectRowIndexes(IndexSet(integer: nextRow), byExtendingSelection: false)
            populateFilterEditor(at: nextRow)
        } else {
            clearFilterEditor()
        }
    }

    @objc private func commitFilterEdit() {
        let row = filterTable.selectedRow
        guard row >= 0 && row < customFilters.count else { return }
        let name = filterNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        customFilters[row].name = name.isEmpty ? "未命名筛选器" : name
        customFilters[row].extensions = CustomFilter.parseExtensions(from: filterExtsField.stringValue)
        customFilters[row].extraQuery = filterExtraQueryField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        customFilters[row].foldersOnly = (filterFoldersOnlyCheckbox.state == .on)
        filterTable.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
    }

    @objc private func resetDefaults() {
        AppSettings.shared.resetDefaults()
        loadSettings()
    }

    @objc private func closeSettings() {
        window?.orderOut(nil)
    }

    @objc private func addMCPAllowedPath() {
        chooseFolder { [weak self] path in
            guard let self else { return }
            if !self.mcpAllowedPaths.contains(path) {
                self.mcpAllowedPaths.append(path)
                self.mcpAllowedTable.reloadData()
            }
        }
    }

    @objc private func removeMCPAllowedPath() {
        let row = mcpAllowedTable.selectedRow
        guard row >= 0 && row < mcpAllowedPaths.count else { return }
        mcpAllowedPaths.remove(at: row)
        mcpAllowedTable.reloadData()
    }

    @objc private func copyMCPConfigJSON() {
        let execPath = Bundle.main.executablePath ?? "/Applications/FileRay.app/Contents/MacOS/FileRay"
        let json = MCPBridge.sampleMCPConfigJSON(executablePath: execPath)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(json, forType: .string)
        mcpCopyFeedbackLabel.stringValue = "已复制到剪贴板"
    }

    @objc private func saveSettings() {
        commitFilterEdit()

        let s = AppSettings.shared
        let newExcludedExts = CustomFilter.parseExtensions(from: excludedExtsField.stringValue)
        let newIndexApp = (indexAppBundlesCheckbox.state == .on)
        let newIndexHidden = (indexHiddenCheckbox.state == .on)

        let needsRescan =
            AppSettings.normalizePaths(includePaths) != AppSettings.normalizePaths(s.includePaths) ||
            AppSettings.normalizePaths(excludePaths) != AppSettings.normalizePaths(s.excludePaths) ||
            newExcludedExts != s.excludedExtensions ||
            newIndexApp != s.indexAppBundleContents ||
            newIndexHidden != s.indexHiddenFiles

        let wantLaunch = (launchAtLoginCheckbox.state == .on)
        s.launchAtLogin = wantLaunch
        _ = LaunchAtLoginManager.setEnabled(wantLaunch)

        s.scanOnStartup = (scanOnStartupCheckbox.state == .on)
        s.startHiddenInMenuBar = (startHiddenCheckbox.state == .on)
        s.idleMemorySaverEnabled = (idleSaverCheckbox.state == .on)
        let idleIdx = max(0, min(idleMinuteOptions.count - 1, idleMinutesPopUp.indexOfSelectedItem))
        s.idleMemorySaverMinutes = idleMinuteOptions[idleIdx]

        s.includePaths = includePaths
        s.excludePaths = excludePaths
        s.excludedExtensions = newExcludedExts
        s.indexAppBundleContents = newIndexApp
        s.indexHiddenFiles = newIndexHidden

        s.foldersFirst = (foldersFirstCheckbox.state == .on)
        s.hideResultsWhenEmpty = (hideEmptyCheckbox.state == .on)
        s.selectAllOnFocus = (selectAllFocusCheckbox.state == .on)
        s.singleClickOpen = (singleClickOpenCheckbox.state == .on)
        s.rowDensity = RowDensity(rawValue: rowDensityPopUp.indexOfSelectedItem) ?? .normal
        let dIdx = max(0, min(debounceOptions.count - 1, debouncePopUp.indexOfSelectedItem))
        s.searchDebounceMs = debounceOptions[dIdx]

        s.customFilters = customFilters

        s.mcpEnabled = (mcpEnabledCheckbox.state == .on)
        s.mcpHideSensitivePaths = (mcpHideSensitiveCheckbox.state == .on)
        s.mcpAllowedPaths = mcpAllowedPaths

        window?.orderOut(nil)
        onSettingsSaved(needsRescan)
    }
}
