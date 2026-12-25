import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// High-speed main-thread icon cache so SwiftUI layout and live window resizing never trigger
/// synchronous `NSWorkspace.shared.icon(forFile:)` IPC per row per frame.
@MainActor
public final class IconCache {
    public static let shared = IconCache()

    private let cache = NSCache<NSString, NSImage>()
    private let genericFolderIcon: NSImage
    private let specialFolderPaths: Set<String>

    private init() {
        cache.countLimit = 128
        cache.totalCostLimit = 8 * 1024 * 1024
        self.genericFolderIcon = NSWorkspace.shared.icon(for: .folder)

        let home = NSHomeDirectory()
        self.specialFolderPaths = [
            "/",
            home,
            "\(home)/Desktop",
            "\(home)/Documents",
            "\(home)/Downloads",
            "\(home)/Pictures",
            "\(home)/Music",
            "\(home)/Movies",
            "\(home)/Public",
            "\(home)/Library",
            "\(home)/.Trash",
            "/Applications",
            "/System/Applications",
            "/Users"
        ]
    }

    public func icon(forPath path: String, isDirectory: Bool, isAppBundle: Bool) -> NSImage {
        let key = cacheKey(forPath: path, isDirectory: isDirectory, isAppBundle: isAppBundle)
        if let cached = cache.object(forKey: key as NSString) {
            return cached
        }

        let resolved = loadIcon(forPath: path, isDirectory: isDirectory, isAppBundle: isAppBundle)
        cache.setObject(resolved, forKey: key as NSString, cost: 64 * 1024)
        return resolved
    }

    public func clearTransientCache() {
        cache.removeAllObjects()
    }

    private func cacheKey(forPath path: String, isDirectory: Bool, isAppBundle: Bool) -> String {
        if isAppBundle || specialFolderPaths.contains(path) || path.hasPrefix("/Volumes/") {
            return "path:\(path)"
        }
        if isDirectory {
            return "dir:generic"
        }
        let ext = (path as NSString).pathExtension.lowercased()
        if ext.isEmpty {
            return "ext:__none__"
        }
        if ext == "icns" || ext == "app" || ext == "prefpane" {
            return "path:\(path)"
        }
        return "ext:\(ext)"
    }

    private func loadIcon(forPath path: String, isDirectory: Bool, isAppBundle: Bool) -> NSImage {
        if isDirectory && !isAppBundle && !specialFolderPaths.contains(path) && !path.hasPrefix("/Volumes/") {
            return genericFolderIcon
        }
        if !isDirectory && !isAppBundle {
            let ext = (path as NSString).pathExtension.lowercased()
            if !ext.isEmpty, let utType = UTType(filenameExtension: ext) {
                return NSWorkspace.shared.icon(for: utType)
            }
        }
        return NSWorkspace.shared.icon(forFile: path)
    }
}

/// Equatable cached macOS file icon view — O(1) lookup, zero IPC during window resize.
struct FileIconView: View, Equatable {
    let path: String
    let isDirectory: Bool
    let isAppBundle: Bool
    let size: CGFloat

    init(path: String, isDirectory: Bool = false, isAppBundle: Bool = false, size: CGFloat) {
        self.path = path
        self.isDirectory = isDirectory
        self.isAppBundle = isAppBundle
        self.size = size
    }

    nonisolated static func == (lhs: FileIconView, rhs: FileIconView) -> Bool {
        lhs.path == rhs.path &&
        lhs.isDirectory == rhs.isDirectory &&
        lhs.isAppBundle == rhs.isAppBundle &&
        lhs.size == rhs.size
    }

    var body: some View {
        Image(nsImage: IconCache.shared.icon(forPath: path, isDirectory: isDirectory, isAppBundle: isAppBundle))
            .resizable()
            .interpolation(.medium)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }
}
