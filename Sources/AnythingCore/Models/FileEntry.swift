import Foundation

/// 轻量级文件索引条目：
/// 使用 `parentIndex` 指向目录表而非重复存储完整父路径字符串，
/// 使用 Unix 时间戳存储修改/创建时间，最大程度压低百万级数据下的内存占用。
public struct FileEntry {
    /// 仅文件名（不包含父路径）
    public let name: String
    /// 父目录在 `FileIndex.directories` 中的索引，-1 表示无父目录（根）
    public var parentIndex: Int32
    /// 文件大小（字节），目录统一为 0
    public let size: Int64
    /// 修改时间（Unix 时间戳，秒）
    public let mtime: Int64
    /// 创建时间（Unix 时间戳，秒）
    public let ctime: Int64
    /// 标记位
    public let flags: Flags

    public init(name: String, parentIndex: Int32, size: Int64, mtime: Int64, ctime: Int64, flags: Flags) {
        self.name = name
        self.parentIndex = parentIndex
        self.size = size
        self.mtime = mtime
        self.ctime = ctime
        self.flags = flags
    }

    public struct Flags: OptionSet {
        public let rawValue: UInt8

        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let isDirectory = Flags(rawValue: 1 << 0)
        public static let isHidden    = Flags(rawValue: 1 << 1)
        public static let isSymlink   = Flags(rawValue: 1 << 2)
        public static let isExecutable = Flags(rawValue: 1 << 3)
        public static let isAppBundle = Flags(rawValue: 1 << 4)
    }

    public var isDirectory: Bool { flags.contains(.isDirectory) }
    public var isHidden: Bool { flags.contains(.isHidden) }
    public var isSymlink: Bool { flags.contains(.isSymlink) }
    public var isExecutable: Bool { flags.contains(.isExecutable) }
    public var isAppBundle: Bool { flags.contains(.isAppBundle) }

    /// 供筛选器使用的扩展名（小写，不含点）
    public var fileExtensionLowercased: String {
        guard !isDirectory else { return "" }
        guard let dotIndex = name.lastIndex(of: "."), dotIndex != name.startIndex else {
            return ""
        }
        return String(name[name.index(after: dotIndex)...]).lowercased()
    }
}

/// 顶部筛选器内置分类
public enum FileCategory: Int, CaseIterable {
    case all = 0
    case folder
    case image
    case video
    case audio
    case document
    case archive
    case executable

    public var title: String {
        switch self {
        case .all: return "全部"
        case .folder: return "文件夹"
        case .image: return "图片"
        case .video: return "视频"
        case .audio: return "音频"
        case .document: return "文档"
        case .archive: return "压缩包"
        case .executable: return "可执行文件"
        }
    }

    private static let imageExts: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif",
        "svg", "ico", "raw", "cr2", "nef", "arw", "dng", "psd", "ai", "avif", "jxl"
    ]
    private static let videoExts: Set<String> = [
        "mp4", "mov", "mkv", "avi", "wmv", "flv", "webm", "m4v", "mpg", "mpeg",
        "3gp", "ts", "mts", "m2ts", "rmvb", "ogv"
    ]
    private static let audioExts: Set<String> = [
        "mp3", "wav", "flac", "aac", "m4a", "ogg", "opus", "wma", "aiff", "aif",
        "alac", "ape", "mid", "midi"
    ]
    private static let documentExts: Set<String> = [
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "md", "rtf",
        "csv", "tsv", "json", "xml", "yaml", "yml", "html", "htm", "pages",
        "numbers", "key", "epub", "mobi", "tex", "log", "ini", "toml", "conf"
    ]
    private static let archiveExts: Set<String> = [
        "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "dmg", "iso",
        "pkg", "zst", "lz4", "cab", "cpio", "jar", "war"
    ]
    private static let executableExts: Set<String> = [
        "app", "command", "tool", "sh", "zsh", "bash", "dylib", "so", "bin"
    ]

    public var bitMask: UInt8 {
        switch self {
        case .all: return 0
        case .folder: return 1 << 0
        case .image: return 1 << 1
        case .video: return 1 << 2
        case .audio: return 1 << 3
        case .document: return 1 << 4
        case .archive: return 1 << 5
        case .executable: return 1 << 6
        }
    }

    /// 预计算单个条目的 1 字节分类位掩码，与 `matches(_:)` 语义 100% 一致
    public static func categoryMask(for entry: FileEntry) -> UInt8 {
        var mask: UInt8 = 0
        if entry.isDirectory {
            mask |= FileCategory.folder.bitMask
            if entry.isExecutable || entry.isAppBundle {
                mask |= FileCategory.executable.bitMask
            }
            return mask
        }
        let ext = entry.fileExtensionLowercased
        if !ext.isEmpty {
            if imageExts.contains(ext) { mask |= FileCategory.image.bitMask }
            else if videoExts.contains(ext) { mask |= FileCategory.video.bitMask }
            else if audioExts.contains(ext) { mask |= FileCategory.audio.bitMask }
            else if documentExts.contains(ext) { mask |= FileCategory.document.bitMask }
            else if archiveExts.contains(ext) { mask |= FileCategory.archive.bitMask }
            if executableExts.contains(ext) { mask |= FileCategory.executable.bitMask }
        }
        if entry.isExecutable || entry.isAppBundle {
            mask |= FileCategory.executable.bitMask
        }
        return mask
    }

    public func matches(_ entry: FileEntry) -> Bool {
        switch self {
        case .all:
            return true
        case .folder:
            return entry.isDirectory
        case .image:
            return !entry.isDirectory && Self.imageExts.contains(entry.fileExtensionLowercased)
        case .video:
            return !entry.isDirectory && Self.videoExts.contains(entry.fileExtensionLowercased)
        case .audio:
            return !entry.isDirectory && Self.audioExts.contains(entry.fileExtensionLowercased)
        case .document:
            return !entry.isDirectory && Self.documentExts.contains(entry.fileExtensionLowercased)
        case .archive:
            return !entry.isDirectory && Self.archiveExts.contains(entry.fileExtensionLowercased)
        case .executable:
            return entry.isExecutable || entry.isAppBundle || Self.executableExts.contains(entry.fileExtensionLowercased)
        }
    }
}

/// 用户自定义筛选器（支持按扩展名列表、仅文件夹以及附加搜索语法过滤）
public struct CustomFilter: Codable, Equatable, Identifiable {
    public let id: String
    public var name: String
    /// 扩展名列表（小写、不含前导点，例如 ["swift", "rs", "go"]）
    public var extensions: [String]
    /// 附加查询语句（例如 "!node_modules !.git"）
    public var extraQuery: String
    /// 仅匹配文件夹
    public var foldersOnly: Bool

    public init(
        id: String = UUID().uuidString,
        name: String,
        extensions: [String] = [],
        extraQuery: String = "",
        foldersOnly: Bool = false
    ) {
        self.id = id
        self.name = name
        self.extensions = Self.normalizeExtensions(extensions)
        self.extraQuery = extraQuery
        self.foldersOnly = foldersOnly
    }

    public static func normalizeExtensions(_ raw: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for item in raw {
            var ext = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            while ext.hasPrefix(".") || ext.hasPrefix("*") {
                ext.removeFirst()
            }
            guard !ext.isEmpty else { continue }
            if seen.insert(ext).inserted {
                result.append(ext)
            }
        }
        return result
    }

    public static func parseExtensions(from text: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",; \n\t")
        let tokens = text.components(separatedBy: separators)
        return normalizeExtensions(tokens)
    }

    public func matchesEntry(_ entry: FileEntry, extensionSet: Set<String>) -> Bool {
        if foldersOnly {
            return entry.isDirectory
        }
        if extensionSet.isEmpty {
            return true
        }
        return !entry.isDirectory && extensionSet.contains(entry.fileExtensionLowercased)
    }
}

/// 排序列枚举
public enum SortColumn: String {
    case name
    case path
    case size
    case type
    case mtime
    case ctime
}

/// 结果列表行高密度
public enum RowDensity: Int, CaseIterable {
    case compact = 0
    case normal = 1
    case comfortable = 2

    public var title: String {
        switch self {
        case .compact: return "紧凑 (18pt)"
        case .normal: return "标准 (20pt)"
        case .comfortable: return "宽松 (24pt)"
        }
    }

    public var rowHeight: CGFloat {
        switch self {
        case .compact: return 18
        case .normal: return 20
        case .comfortable: return 24
        }
    }
}

/// 应用持久化设置（黑名单/白名单、搜索选项、自定义筛选器、开机启动、闲时省内存、外观行为）
public final class AppSettings {
    public static let shared = AppSettings()

    private let defaults = UserDefaults.standard

    private enum Keys {
        static let includePaths = "includePaths"
        static let excludePaths = "excludePaths"
        static let excludedExtensions = "excludedExtensions"
        static let indexAppBundleContents = "indexAppBundleContents"
        static let indexHiddenFiles = "indexHiddenFiles"
        static let matchPath = "matchPath"
        static let matchCase = "matchCase"
        static let useRegex = "useRegex"
        static let visibleColumns = "visibleColumns"
        static let customFilters = "customFilters"
        static let launchAtLogin = "launchAtLogin"
        static let scanOnStartup = "scanOnStartup"
        static let startHiddenInMenuBar = "startHiddenInMenuBar"
        static let idleMemorySaverEnabled = "idleMemorySaverEnabled"
        static let idleMemorySaverMinutes = "idleMemorySaverMinutes"
        static let foldersFirst = "foldersFirst"
        static let hideResultsWhenEmpty = "hideResultsWhenEmpty"
        static let singleClickOpen = "singleClickOpen"
        static let selectAllOnFocus = "selectAllOnFocus"
        static let searchDebounceMs = "searchDebounceMs"
        static let rowDensity = "rowDensity"
        static let mcpEnabled = "mcpEnabled"
        static let mcpAllowedPaths = "mcpAllowedPaths"
        static let mcpHideSensitivePaths = "mcpHideSensitivePaths"
    }

    public static let defaultIncludePaths: [String] = [
        NSHomeDirectory(),
        "/Applications"
    ]

    public static let defaultExcludePaths: [String] = [
        "/System",
        "/dev",
        "/private/var/vm",
        "/Library/Caches",
        "/private/tmp",
        "/private/var/folders",
        "/Volumes",
        (NSHomeDirectory() as NSString).appendingPathComponent("Library/Caches"),
        (NSHomeDirectory() as NSString).appendingPathComponent(".Trash")
    ]

    public static let defaultCustomFilters: [CustomFilter] = [
        CustomFilter(
            id: "preset-source-code",
            name: "代码源码",
            extensions: ["swift", "c", "cpp", "h", "hpp", "m", "mm", "py", "js", "ts", "tsx", "jsx", "go", "rs", "java", "kt", "sh", "zsh", "json", "yaml", "yml", "toml"],
            extraQuery: "",
            foldersOnly: false
        ),
        CustomFilter(
            id: "preset-ebooks",
            name: "PDF 与电子书",
            extensions: ["pdf", "epub", "mobi", "azw3", "djvu"],
            extraQuery: "",
            foldersOnly: false
        )
    ]

    public var includePaths: [String] {
        get {
            guard let stored = defaults.stringArray(forKey: Keys.includePaths), !stored.isEmpty else {
                return Self.defaultIncludePaths
            }
            return stored
        }
        set {
            defaults.set(Self.normalizePaths(newValue), forKey: Keys.includePaths)
        }
    }

    public var excludePaths: [String] {
        get {
            guard let stored = defaults.stringArray(forKey: Keys.excludePaths) else {
                return Self.defaultExcludePaths
            }
            return stored
        }
        set {
            defaults.set(Self.normalizePaths(newValue), forKey: Keys.excludePaths)
        }
    }

    public var excludedExtensions: [String] {
        get {
            defaults.stringArray(forKey: Keys.excludedExtensions) ?? []
        }
        set {
            defaults.set(CustomFilter.normalizeExtensions(newValue), forKey: Keys.excludedExtensions)
        }
    }

    public var indexAppBundleContents: Bool {
        get { defaults.bool(forKey: Keys.indexAppBundleContents) }
        set { defaults.set(newValue, forKey: Keys.indexAppBundleContents) }
    }

    public var indexHiddenFiles: Bool {
        get {
            if defaults.object(forKey: Keys.indexHiddenFiles) == nil { return true }
            return defaults.bool(forKey: Keys.indexHiddenFiles)
        }
        set { defaults.set(newValue, forKey: Keys.indexHiddenFiles) }
    }

    public var matchPath: Bool {
        get { defaults.bool(forKey: Keys.matchPath) }
        set { defaults.set(newValue, forKey: Keys.matchPath) }
    }

    public var matchCase: Bool {
        get { defaults.bool(forKey: Keys.matchCase) }
        set { defaults.set(newValue, forKey: Keys.matchCase) }
    }

    public var useRegex: Bool {
        get { defaults.bool(forKey: Keys.useRegex) }
        set { defaults.set(newValue, forKey: Keys.useRegex) }
    }

    public var customFilters: [CustomFilter] {
        get {
            guard let data = defaults.data(forKey: Keys.customFilters),
                  let decoded = try? JSONDecoder().decode([CustomFilter].self, from: data) else {
                return Self.defaultCustomFilters
            }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Keys.customFilters)
            }
        }
    }

    public var launchAtLogin: Bool {
        get { defaults.bool(forKey: Keys.launchAtLogin) }
        set { defaults.set(newValue, forKey: Keys.launchAtLogin) }
    }

    public var scanOnStartup: Bool {
        get {
            if defaults.object(forKey: Keys.scanOnStartup) == nil { return true }
            return defaults.bool(forKey: Keys.scanOnStartup)
        }
        set { defaults.set(newValue, forKey: Keys.scanOnStartup) }
    }

    public var startHiddenInMenuBar: Bool {
        get { defaults.bool(forKey: Keys.startHiddenInMenuBar) }
        set { defaults.set(newValue, forKey: Keys.startHiddenInMenuBar) }
    }

    public var idleMemorySaverEnabled: Bool {
        get {
            if defaults.object(forKey: Keys.idleMemorySaverEnabled) == nil { return true }
            return defaults.bool(forKey: Keys.idleMemorySaverEnabled)
        }
        set { defaults.set(newValue, forKey: Keys.idleMemorySaverEnabled) }
    }

    public var idleMemorySaverMinutes: Int {
        get {
            let v = defaults.integer(forKey: Keys.idleMemorySaverMinutes)
            return v > 0 ? v : 10
        }
        set { defaults.set(max(1, newValue), forKey: Keys.idleMemorySaverMinutes) }
    }

    public var foldersFirst: Bool {
        get {
            if defaults.object(forKey: Keys.foldersFirst) == nil { return true }
            return defaults.bool(forKey: Keys.foldersFirst)
        }
        set { defaults.set(newValue, forKey: Keys.foldersFirst) }
    }

    public var hideResultsWhenEmpty: Bool {
        get { defaults.bool(forKey: Keys.hideResultsWhenEmpty) }
        set { defaults.set(newValue, forKey: Keys.hideResultsWhenEmpty) }
    }

    public var singleClickOpen: Bool {
        get { defaults.bool(forKey: Keys.singleClickOpen) }
        set { defaults.set(newValue, forKey: Keys.singleClickOpen) }
    }

    public var selectAllOnFocus: Bool {
        get {
            if defaults.object(forKey: Keys.selectAllOnFocus) == nil { return true }
            return defaults.bool(forKey: Keys.selectAllOnFocus)
        }
        set { defaults.set(newValue, forKey: Keys.selectAllOnFocus) }
    }

    public var searchDebounceMs: Int {
        get {
            if defaults.object(forKey: Keys.searchDebounceMs) == nil { return 150 }
            return max(0, min(1000, defaults.integer(forKey: Keys.searchDebounceMs)))
        }
        set { defaults.set(max(0, min(1000, newValue)), forKey: Keys.searchDebounceMs) }
    }

    public var rowDensity: RowDensity {
        get {
            if defaults.object(forKey: Keys.rowDensity) == nil { return .normal }
            return RowDensity(rawValue: defaults.integer(forKey: Keys.rowDensity)) ?? .normal
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.rowDensity) }
    }

    public var visibleColumns: [String: Bool] {
        get {
            defaults.dictionary(forKey: Keys.visibleColumns) as? [String: Bool] ?? [:]
        }
        set {
            defaults.set(newValue, forKey: Keys.visibleColumns)
        }
    }

    public var mcpEnabled: Bool {
        get {
            if defaults.object(forKey: Keys.mcpEnabled) == nil { return true }
            return defaults.bool(forKey: Keys.mcpEnabled)
        }
        set { defaults.set(newValue, forKey: Keys.mcpEnabled) }
    }

    public var mcpAllowedPaths: [String] {
        get {
            defaults.stringArray(forKey: Keys.mcpAllowedPaths) ?? []
        }
        set {
            defaults.set(Self.normalizePaths(newValue), forKey: Keys.mcpAllowedPaths)
        }
    }

    public var mcpHideSensitivePaths: Bool {
        get {
            if defaults.object(forKey: Keys.mcpHideSensitivePaths) == nil { return true }
            return defaults.bool(forKey: Keys.mcpHideSensitivePaths)
        }
        set { defaults.set(newValue, forKey: Keys.mcpHideSensitivePaths) }
    }

    public func resetDefaults() {
        includePaths = Self.defaultIncludePaths
        excludePaths = Self.defaultExcludePaths
        excludedExtensions = []
        indexAppBundleContents = false
        indexHiddenFiles = true
        matchPath = false
        matchCase = false
        useRegex = false
        customFilters = Self.defaultCustomFilters
        scanOnStartup = true
        startHiddenInMenuBar = false
        idleMemorySaverEnabled = true
        idleMemorySaverMinutes = 10
        foldersFirst = true
        hideResultsWhenEmpty = false
        singleClickOpen = false
        selectAllOnFocus = true
        searchDebounceMs = 150
        rowDensity = .normal
        mcpEnabled = true
        mcpAllowedPaths = []
        mcpHideSensitivePaths = true
    }

    public static func normalizePaths(_ paths: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in paths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var expanded = (trimmed as NSString).expandingTildeInPath
            while expanded.count > 1 && expanded.hasSuffix("/") {
                expanded.removeLast()
            }
            if seen.insert(expanded).inserted {
                result.append(expanded)
            }
        }
        return result
    }
}
