import Foundation

/// 基于用户级 macOS LaunchAgent (`~/Library/LaunchAgents/com.local.Anything.plist`) 的开机自启动管理。
/// 相比仅限签名 `.app` 的 SMAppService，LaunchAgent 完美兼容未打包的本地可执行文件。
public enum LaunchAtLoginManager {
    public static let label = "com.local.Anything"

    public static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
    }

    public static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    @discardableResult
    public static func setEnabled(_ enabled: Bool, executablePath: String? = Bundle.main.executablePath) -> Bool {
        let fm = FileManager.default
        if !enabled {
            if fm.fileExists(atPath: plistURL.path) {
                do {
                    try fm.removeItem(at: plistURL)
                } catch {
                    return false
                }
            }
            return true
        }

        guard let execPath = executablePath, !execPath.isEmpty else {
            return false
        }

        let dir = plistURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [execPath],
                "RunAtLoad": true,
                "KeepAlive": false,
                "ProcessType": "Interactive"
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
