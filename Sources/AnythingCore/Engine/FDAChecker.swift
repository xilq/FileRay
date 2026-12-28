import AppKit

/// 检测并引导用户开启系统 Full Disk Access（完全磁盘访问权限）
public enum FDAChecker {
    /// 探测是否已具备完全磁盘访问权限。
    /// 通过尝试打开受 TCC 保护的目录（如 Safari / Mail / TCC 数据库）判断。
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

    /// 打开系统设置 -> 隐私与安全性 -> 完全磁盘访问权限
    public static func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
