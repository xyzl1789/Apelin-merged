import ApelinCore
import Foundation

/// 文件戳检查和整份待办文件的解码都在此 actor 上执行，不占用 UI 主线程。
actor ChatTodoReader {
    private struct Stamp: Equatable {
        let device: UInt64
        let inode: UInt64
        let modified: Date
        let size: UInt64

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let device = attributes[.systemNumber] as? NSNumber,
                  let inode = attributes[.systemFileNumber] as? NSNumber,
                  let modified = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? NSNumber else { return nil }
            self.device = device.uint64Value
            self.inode = inode.uint64Value
            self.modified = modified
            self.size = size.uint64Value
        }
    }

    private struct Cached {
        let stamp: Stamp
        let list: TodoList
    }

    private let root: URL
    private var cache: [String: Cached] = [:]
    private var recent: [String] = []

    init(root: URL) { self.root = root }

    func list(for sessionID: String) throws -> TodoList {
        try Task.checkCancellation()
        let url = root.appendingPathComponent("Todos.json")
        let before = Stamp(url)
        if let before, let cached = cache[sessionID], cached.stamp == before {
            touch(sessionID)
            return cached.list
        }
        // 失败保持抛出，不把未读取成功的文件缓存成空列表。
        let list = try TodoStore(root: root).readList(for: sessionID)
        if let before, before == Stamp(url) {
            cache[sessionID] = Cached(stamp: before, list: list)
            touch(sessionID)
        } else {
            cache[sessionID] = nil
        }
        return list
    }

    private func touch(_ sessionID: String) {
        recent.removeAll { $0 == sessionID }
        recent.append(sessionID)
        while recent.count > 8 { cache[recent.removeFirst()] = nil }
    }
}
