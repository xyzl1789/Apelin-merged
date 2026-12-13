import ApelinCore
import ApelinProtocol
import Foundation

/// 只读取当前宿主的安装根，不执行待检测程序，也不向其他环境查找。
enum DevelopmentToolStatus {
    static func rows(installRoot: String) -> [DevelopmentToolRow] {
        let root = CanonicalPath.resolve(installRoot)
        let database = root.map { DpkgStatusDatabase(installRoot: $0) }
        let packages = (try? database?.installedPackages()) ?? [:]
        return ["ldid", "git", "python3"].map { program in
            let missing = DevelopmentToolRow(packageID: program, program: program)
            guard let root else { return missing }
            let path = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("usr/bin/" + program).path
            guard let resolved = CanonicalPath.resolve(path), CanonicalPath.isCanonical(resolved, inside: root),
                  FileManager.default.isExecutableFile(atPath: resolved),
                  (try? URL(fileURLWithPath: resolved).resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            else { return missing }
            var row = DevelopmentToolRow(packageID: program, program: program, path: path)
            if let info = packages[program], info.isInstalled, !info.version.isEmpty { row.version = info.version }
            return row
        }
    }
}
