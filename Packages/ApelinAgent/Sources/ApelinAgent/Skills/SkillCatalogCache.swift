import Darwin
import Foundation

final class SkillCatalogCache: @unchecked Sendable {
    typealias Catalog = (skills: [SkillDocument], diagnostics: [SkillProblem])

    private struct Entry {
        var fingerprint: String
        var metadata: Catalog?
        var full: Catalog?
    }

    static let shared = SkillCatalogCache()
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var order: [String] = []
    private let maximumEntries = 16
    private static let maximumWalkDepth = 32

    func load(
        userDirectory: URL,
        includeBodies: Bool,
        forceRefresh: Bool,
        build: () -> Catalog,
    ) -> Catalog {
        let key = userDirectory.standardizedFileURL.path
        guard let fingerprint = Self.fingerprint(userDirectory) else { return build() }
        lock.lock()
        if !forceRefresh, let entry = entries[key], entry.fingerprint == fingerprint {
            if includeBodies, let full = entry.full {
                lock.unlock()
                return full
            }
            if !includeBodies {
                if let metadata = entry.metadata {
                    lock.unlock()
                    return metadata
                }
                if let full = entry.full {
                    let metadata = (full.skills.map(\.metadataOnly), full.diagnostics)
                    var updated = entry
                    updated.metadata = metadata
                    entries[key] = updated
                    lock.unlock()
                    return metadata
                }
            }
        }
        lock.unlock()

        let built = build()
        lock.lock()
        var entry = entries[key].flatMap { $0.fingerprint == fingerprint ? $0 : nil }
            ?? Entry(fingerprint: fingerprint, metadata: nil, full: nil)
        if includeBodies {
            entry.full = built
        } else {
            entry.metadata = built
        }
        if entries[key] == nil {
            if order.count >= maximumEntries {
                entries.removeValue(forKey: order.removeFirst())
            }
            order.append(key)
        }
        entries[key] = entry
        lock.unlock()
        return built
    }

    func invalidate(userDirectory: URL) {
        let key = userDirectory.standardizedFileURL.path
        lock.lock()
        entries.removeValue(forKey: key)
        order.removeAll { $0 == key }
        lock.unlock()
    }

    private static func fingerprint(_ userDirectory: URL) -> String? {
        let root = userDirectory.standardizedFileURL
        var parts: [String] = []
        var remainingEntries = 16_384
        var visited: Set<String> = []

        func stamp(_ path: String) -> (stat, Bool)? {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            if info.st_mode & S_IFMT == S_IFLNK { return (info, true) }
            guard info.st_mode & S_IFMT == S_IFDIR || info.st_mode & S_IFMT == S_IFREG else { return nil }
            return (info, false)
        }

        func describe(_ path: String, _ info: stat) -> String {
            "\(path)|\(info.st_dev)|\(info.st_ino)|\(info.st_mode)|\(info.st_size)|\(info.st_mtimespec.tv_sec)|\(info.st_mtimespec.tv_nsec)|\(info.st_ctimespec.tv_sec)|\(info.st_ctimespec.tv_nsec)"
        }

        let activation = root.deletingLastPathComponent().appendingPathComponent("skill-activation.json").path
        if let value = stamp(activation) {
            guard !value.1 else { return nil }
            parts.append(describe("activation", value.0))
        } else {
            parts.append("activation:missing")
        }

        func walk(_ directory: URL, relative: String, depth: Int) -> Bool {
            guard depth <= maximumWalkDepth, remainingEntries > 0,
                  let value = stamp(directory.path), !value.1,
                  value.0.st_mode & S_IFMT == S_IFDIR else { return false }
            let identifier = "\(value.0.st_dev):\(value.0.st_ino)"
            guard visited.insert(identifier).inserted else { return false }
            remainingEntries -= 1
            parts.append(describe(relative, value.0))
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() else { return false }
            for name in entries where !name.hasPrefix(".") && name != "node_modules" {
                guard remainingEntries > 0 else { return false }
                let child = directory.appendingPathComponent(name)
                guard let childValue = stamp(child.path), !childValue.1 else { return false }
                remainingEntries -= 1
                let childRelative = relative.isEmpty ? name : relative + "/" + name
                parts.append(describe(childRelative, childValue.0))
                if childValue.0.st_mode & S_IFMT == S_IFDIR, !walk(child, relative: childRelative, depth: depth + 1) {
                    return false
                }
            }
            return true
        }

        var rootInfo = stat()
        if lstat(root.path, &rootInfo) == 0 {
            guard walk(root, relative: "", depth: 0) else { return nil }
        } else if errno == ENOENT {
            parts.append("skills:missing")
        } else {
            return nil
        }
        return parts.joined(separator: "\n")
    }
}
