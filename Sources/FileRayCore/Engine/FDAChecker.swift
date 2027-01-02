import AppKit
import Darwin

/// 受 macOS TCC 保护的常见单目录定义
public struct ProtectedFolder: Sendable, Identifiable {
    public let id: String
    public let displayName: String
    public let path: String
    public let settingsURLString: String

    public init(id: String, displayName: String, path: String, settingsURLString: String) {
        self.id = id
        self.displayName = displayName
        self.path = path
        self.settingsURLString = settingsURLString
    }
}

/// 单目录访问权限状态
public enum FolderAccessState: Sendable, Equatable {
    case granted
    case denied
    case notDetermined
    case notPresent
}

/// 检测并引导用户开启系统 Full Disk Access（完全磁盘访问权限）及单目录访问权限
public enum FDAChecker {
    private static let promptedFoldersDefaultsKey = "FileRay.PromptedProtectedFolders"

    /// 常见受 TCC 保护的个人目录列表
    public static var protectedFolders: [ProtectedFolder] {
        let home = NSHomeDirectory() as NSString
        return [
            ProtectedFolder(
                id: "desktop",
                displayName: "桌面 (Desktop)",
                path: home.appendingPathComponent("Desktop"),
                settingsURLString: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
            ),
            ProtectedFolder(
                id: "documents",
                displayName: "文稿 (Documents)",
                path: home.appendingPathComponent("Documents"),
                settingsURLString: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
            ),
            ProtectedFolder(
                id: "downloads",
                displayName: "下载 (Downloads)",
                path: home.appendingPathComponent("Downloads"),
                settingsURLString: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
            ),
            ProtectedFolder(
                id: "icloud",
                displayName: "iCloud 云盘",
                path: home.appendingPathComponent("Library/Mobile Documents"),
                settingsURLString: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders"
            ),
            ProtectedFolder(
                id: "photos",
                displayName: "照片图库",
                path: home.appendingPathComponent("Pictures/Photos Library.photoslibrary"),
                settingsURLString: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos"
            )
        ]
    }

    /// 探测是否已具备完全磁盘访问权限。
    /// 通过尝试打开受 TCC 保护的系统数据库/目录（不会弹出单目录授权框）判断。
    public static func hasFullDiskAccess() -> Bool {
        let protectedPaths = [
            "/Library/Application Support/com.apple.TCC/TCC.db",
            (NSHomeDirectory() as NSString).appendingPathComponent("Library/Safari/Bookmarks.plist"),
            (NSHomeDirectory() as NSString).appendingPathComponent("Library/Mail")
        ]

        let fm = FileManager.default
        for path in protectedPaths {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if (try? fm.contentsOfDirectory(atPath: path)) != nil {
                    return true
                }
            } else {
                if let handle = FileHandle(forReadingAtPath: path) {
                    try? handle.close()
                    return true
                }
            }
        }
        return false
    }

    /// 无弹窗探测单目录权限状态：
    /// - 已授予 FDA 时直接返回 `.granted`；
    /// - 仅对曾触发过系统询问的目录调用 `opendir`（系统已记录允许/拒绝，不会重复弹窗）；
    /// - 从未触发过询问的目录返回 `.notDetermined`，避免在打开设置时连弹系统框。
    public static func folderAccessState(
        for folder: ProtectedFolder,
        hasFullDiskAccess: Bool? = nil
    ) -> FolderAccessState {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            return .notPresent
        }

        let fda = hasFullDiskAccess ?? self.hasFullDiskAccess()
        if fda {
            return .granted
        }

        let prompted = promptedFolderIDs()
        guard prompted.contains(folder.id) else {
            return .notDetermined
        }

        return probeDirectoryReadable(path: folder.path) ? .granted : .denied
    }

    /// 主动向系统请求某个单目录的访问权限（会触发一次该目录的 TCC 授权框）
    @discardableResult
    public static func requestFolderAccess(_ folder: ProtectedFolder) -> FolderAccessState {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            return .notPresent
        }

        markFolderPrompted(folder.id)
        return probeDirectoryReadable(path: folder.path) ? .granted : .denied
    }

    /// 当用户以受限权限执行全盘扫描后，记录已有目录已进入 TCC 询问状态，以便设置页实时反馈状态
    public static func markAllExistingFoldersPrompted() {
        let fm = FileManager.default
        var set = promptedFolderIDs()
        for folder in protectedFolders {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue {
                set.insert(folder.id)
            }
        }
        UserDefaults.standard.set(Array(set), forKey: promptedFoldersDefaultsKey)
    }

    /// 打开系统设置 -> 隐私与安全性 -> 完全磁盘访问权限
    public static func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 打开系统设置 -> 隐私与安全性 -> 文件与文件夹
    public static func openFilesAndFoldersSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 打开指定受保护目录对应的系统隐私设置页（支持重新授权或禁用）
    public static func openSettings(for folder: ProtectedFolder) {
        if let url = URL(string: folder.settingsURLString) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Helpers

    private static func probeDirectoryReadable(path: String) -> Bool {
        guard let dir = opendir(path) else {
            return false
        }
        closedir(dir)
        return true
    }

    private static func promptedFolderIDs() -> Set<String> {
        let arr = UserDefaults.standard.stringArray(forKey: promptedFoldersDefaultsKey) ?? []
        return Set(arr)
    }

    private static func markFolderPrompted(_ id: String) {
        var set = promptedFolderIDs()
        set.insert(id)
        UserDefaults.standard.set(Array(set), forKey: promptedFoldersDefaultsKey)
    }
}
