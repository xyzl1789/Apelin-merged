import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

/// One stable lock protects read-modify-rename across all session workers. No credentials or prompts.
struct ModelGroupSchedule: Sendable {
    let root: URL
    private struct Entry: Codable {
        var cursor = 0
        var until: [String: Date] = [:]
        var touched = Date()
    }

    private func update<T>(_ group: AgentModelGroup, now: Date, _ change: (inout Entry) -> T) -> T? {
        let file = "model-group-route.json"
        do {
            let root = try ScopedRoot(self.root)
            let dir = open(root.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard dir >= 0 else { return nil }
            defer { close(dir) }
            let lock = openat(dir, ".model-group-route.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, mode_t(0o600))
            guard lock >= 0 else { return nil }
            defer { close(lock) }
            func valid(_ fd: Int32) -> Bool {
                var info = stat()
                return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1
                    && info.st_uid == geteuid() && info.st_mode & 0o022 == 0 && info.st_size <= 2_097_152
            }
            guard valid(lock), flock(lock, LOCK_EX) == 0 else { return nil }
            defer { _ = flock(lock, LOCK_UN) }
            do {
                var entries: [String: Entry] = [:]
                let fd = openat(dir, file, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
                if fd >= 0 {
                    defer { close(fd) }
                    guard valid(fd) else { return nil }
                    let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 2_097_153) ?? Data()
                    entries = try JSONDecoder().decode([String: Entry].self, from: bytes)
                } else if errno != ENOENT { return nil }
                entries = entries.filter { now.timeIntervalSince($0.value.touched) < 30 * 86400 }
                var entry = entries[group.id] ?? Entry()
                entry.until = entry.until.filter { $0.value > now && $0.value.timeIntervalSince(now) <= 86400 }
                entry.touched = now
                let result = change(&entry)
                entries[group.id] = entry
                let data = try JSONEncoder().encode(entries)
                guard data.count <= 2_097_152 else { return nil }
                let tmp = ".route-" + UUID().uuidString
                let output = openat(dir, tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
                guard output >= 0 else { return nil }
                defer { close(output); unlinkat(dir, tmp, 0) }
                try FileHandle(fileDescriptor: output, closeOnDealloc: false).write(contentsOf: data)
                guard renameat(dir, tmp, dir, file) == 0 else { return nil }
                return result
            }
        } catch { return nil } // Unavailable shared state must never block chat.
    }

    private func key(_ member: WorkflowModel) -> String { (member.accountID ?? member.provider.storeID) + ":" + member.model }

    func order(_ group: AgentModelGroup, now: Date = Date()) -> [WorkflowModel] {
        var seen = Set<String>()
        let members = group.members.filter { seen.insert(key($0)).inserted }
        guard !members.isEmpty else { return [] }
        return update(group, now: now) { entry in
            let start = group.strategy == .roundRobin ? max(0, entry.cursor) % members.count : 0
            let rotated = Array(members[start...]) + Array(members[..<start])
            let ready = rotated.filter { entry.until[key($0)] == nil }
            // Probe once if all are cooling, preferring the earliest recovery.
            let order = ready.isEmpty ? Array(rotated.sorted { (entry.until[key($0)] ?? now) < (entry.until[key($1)] ?? now) }.prefix(1)) : ready
            if group.strategy == .roundRobin, let first = order.first, let index = members.firstIndex(of: first) {
                entry.cursor = (index + 1) % members.count
            }
            return order
        } ?? members
    }

    func cool(_ member: WorkflowModel, in group: AgentModelGroup, seconds: TimeInterval, now: Date = Date()) {
        _ = update(group, now: now) { entry in
            let id = key(member)
            entry.until[id] = max(entry.until[id] ?? now, now.addingTimeInterval(seconds))
        }
    }
}
