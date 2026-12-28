import AppKit
import UniformTypeIdentifiers

/// 懒加载文件图标与类型描述缓存。
/// 仅在 NSTableView 渲染可见行时按需查询并缓存，完全不拖慢索引构建。
public final class MetadataCache {
    public static let shared = MetadataCache()

    private let iconCache = NSCache<NSString, NSImage>()
    private let typeCache = NSCache<NSString, NSString>()
    private let folderIcon: NSImage
    private let genericFileIcon: NSImage

    private init() {
        iconCache.countLimit = 512
        typeCache.countLimit = 1024

        let folder: NSImage
        if #available(macOS 11.0, *) {
            folder = NSWorkspace.shared.icon(for: .folder)
        } else {
            folder = NSWorkspace.shared.icon(forFileType: NSFileTypeForHFSTypeCode(OSType(kGenericFolderIcon)))
        }
        folder.size = NSSize(width: 16, height: 16)
        self.folderIcon = folder

        let generic: NSImage
        if #available(macOS 11.0, *) {
            generic = NSWorkspace.shared.icon(for: .data)
        } else {
            generic = NSWorkspace.shared.icon(forFileType: NSFileTypeForHFSTypeCode(OSType(kGenericDocumentIcon)))
        }
        generic.size = NSSize(width: 16, height: 16)
        self.genericFileIcon = generic
    }

    public func icon(for entry: FileEntry, fullPath: String) -> NSImage {
        if entry.isAppBundle {
            let key = fullPath as NSString
            if let cached = iconCache.object(forKey: key) {
                return cached
            }
            let img = NSWorkspace.shared.icon(forFile: fullPath)
            img.size = NSSize(width: 16, height: 16)
            iconCache.setObject(img, forKey: key)
            return img
        }

        if entry.isDirectory {
            return folderIcon
        }

        let ext = entry.fileExtensionLowercased
        if ext.isEmpty {
            return genericFileIcon
        }

        let key = ext as NSString
        if let cached = iconCache.object(forKey: key) {
            return cached
        }

        let img: NSImage
        if let utType = UTType(filenameExtension: ext) {
            img = NSWorkspace.shared.icon(for: utType)
        } else {
            img = NSWorkspace.shared.icon(forFile: fullPath)
        }
        img.size = NSSize(width: 16, height: 16)
        iconCache.setObject(img, forKey: key)
        return img
    }

    public func localizedTypeDescription(for entry: FileEntry, fullPath: String) -> String {
        if entry.isAppBundle {
            return "应用程序"
        }
        if entry.isDirectory {
            return "文件夹"
        }

        let ext = entry.fileExtensionLowercased
        if ext.isEmpty {
            return entry.isExecutable ? "可执行文件" : "文件"
        }

        let key = ext as NSString
        if let cached = typeCache.object(forKey: key) {
            return cached as String
        }

        let description: String
        if let utType = UTType(filenameExtension: ext),
           let localized = utType.localizedDescription,
           !localized.isEmpty {
            description = localized
        } else {
            description = "\(ext.uppercased()) 文件"
        }
        typeCache.setObject(description as NSString, forKey: key)
        return description
    }

    /// 闲时节约内存：清空已缓存的文件图标与类型描述
    public func clearCaches() {
        iconCache.removeAllObjects()
        typeCache.removeAllObjects()
    }
}
