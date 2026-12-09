import Darwin
import Foundation
import ApelinCore

/// Removes the retired legacy plugin directory. The current plugin system uses
/// `JSPlugins`; legacy records are intentionally deleted, never migrated or
/// retained as a fallback.
enum LegacyPluginDataCleanup {
    static func remove() {
        let root = DataFolder.app.root
        let legacy = root.appendingPathComponent("Plugins", isDirectory: true)
        var metadata = stat()
        guard lstat(legacy.path, &metadata) == 0,
              (metadata.st_mode & S_IFMT) == S_IFDIR,
              let rootPointer = realpath(root.path, nil),
              let legacyPointer = realpath(legacy.path, nil)
        else { return }
        defer {
            free(rootPointer)
            free(legacyPointer)
        }
        let rootPath = String(cString: rootPointer)
        let legacyPath = String(cString: legacyPointer)
        guard legacyPath == rootPath + "/Plugins" else { return }
        try? FileManager.default.removeItem(atPath: legacyPath)
    }
}
