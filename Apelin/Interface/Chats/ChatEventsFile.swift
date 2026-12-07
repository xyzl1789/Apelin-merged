import ApelinCore
import ApelinProtocol
import Darwin
import Dispatch
import Foundation

/// A conversation's events on disk, beside its record: `Chats/<id>.events.jsonl`,
/// one event per line, appended as they come. The record itself,
/// `Chats/<id>.json`, keeps the conversation's summary, draft and pending
/// sends and says how many events there are, so launching reads a few hundred
/// bytes per chat instead of the megabytes its history can be
/// (`Documents/Plan/Memory.md`).
///
/// A record written before the split still carries its events inline; `load`
/// moves them out once, and a record that cannot be moved keeps working as it
/// was.
///
/// The `seq` of the lines is not a cursor: a reopened session's task replays
/// the history under its own numbering, so a conversation's file holds one
/// ascending run of `seq` per task, each starting below the last. Only the
/// order of the lines is the history.
enum ChatEventsFile {
    static func url(for id: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent(id.uuidString + ".events.jsonl")
    }

    /// Every event the file holds. A line that does not decode — a write cut
    /// short, or a line an earlier version appended twice — is dropped rather
    /// than thrown: one damaged line in the middle of a conversation's file
    /// used to make the whole conversation unopenable, which is far worse than
    /// losing the one line. The count that comes back is what the file really
    /// holds, and `ChatStore` writes it into the head.
    static func read(_ id: UUID, in folder: URL, parallelism: Int = 2) throws -> [TaskEvent] {
        let url = url(for: id, in: folder)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        // 映射读取避免在解码前再复制一份完整历史字节缓冲区。
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        try Task.checkCancellation()
        let events = decodeEveryLine(in: data, parallelism: parallelism)
        try Task.checkCancellation()
        return events
    }

    /// 大型历史只读末尾固定字节数，供首屏显示，不用来计算游标或落盘条数。
    static func readPreview(_ id: UUID, in folder: URL) throws -> [TaskEvent] {
        let file = url(for: id, in: folder)
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let limit = 2 * 1024 * 1024
        let end = try handle.seekToEnd()
        // 小文件直接走全量路径，避免重复读取。
        guard end > UInt64(limit) else { return [] }
        try handle.seek(toOffset: end - UInt64(limit))
        guard let bytes = try handle.read(upToCount: limit),
              let boundary = bytes.firstIndex(of: 0x0A) else { return [] }
        let events = decodeLines(in: bytes[bytes.index(after: boundary)...])
        // 开头可能是半轮，首屏只显示有提问起点的轮次。
        guard let first = events.firstIndex(where: { $0.kind == "prompt" }) else { return [] }
        let start = max(first, ChatHistory.start(of: events, keeping: ChatHistory.turns))
        return Array(events[start...])
    }

    /// The events of every line in `data`, in the order the file holds them.
    ///
    /// A conversation's history can be a quarter of a million lines, and a line
    /// decodes on its own: reading one took seconds on the device that opened
    /// it, which is the wait the reader saw. The file is cut into a few pieces
    /// at line boundaries and the pieces are decoded beside each other, then
    /// put back in order, so the answer is the same array the one-by-one read
    /// gave and only the time it takes differs.
    private static func decodeEveryLine(in data: Data, parallelism: Int) -> [TaskEvent] {
        let pieces = min(max(1, parallelism), max(1, ProcessInfo.processInfo.activeProcessorCount))
        // A small history decodes in one pass: starting threads would cost
        // more than it saves.
        guard pieces > 1, data.count > 256 * 1024 else { return decodeLines(in: data) }
        let bounds = lineBounds(of: data, pieces: pieces)
        guard bounds.count > 2 else { return decodeLines(in: data) }
        let decoded = DecodedPieces(count: bounds.count - 1)
        DispatchQueue.concurrentPerform(iterations: bounds.count - 1) { index in
            decoded.set(decodeLines(in: data[bounds[index]..<bounds[index + 1]]), at: index)
        }
        return decoded.all
    }

    /// The offsets `pieces` slices of `data` start at, each cut just past a
    /// newline, so that no line is split between two slices and every line is
    /// decoded exactly once and whole. The first offset is 0 and the last is
    /// `data.count`.
    private static func lineBounds(of data: Data, pieces: Int) -> [Int] {
        var bounds = [0]
        bounds.reserveCapacity(pieces + 1)
        let step = data.count / pieces
        for index in 1 ..< pieces {
            guard step > 0 else { break }
            var cut = index * step
            guard cut > bounds[bounds.count - 1] else { continue }
            while cut < data.count, data[data.startIndex + cut] != 0x0A { cut += 1 }
            cut = min(cut + 1, data.count)
            guard cut > bounds[bounds.count - 1], cut < data.count else { continue }
            bounds.append(cut)
        }
        bounds.append(data.count)
        return bounds
    }

    /// Every event `bytes` holds. A line that does not decode is dropped, as
    /// `read` drops it.
    private static func decodeLines(in bytes: Data) -> [TaskEvent] {
        let decoder = JSONCoding.decoder()
        var events: [TaskEvent] = []
        for line in bytes.split(separator: 0x0A, omittingEmptySubsequences: true) {
            if Task.isCancelled { break }
            guard let event = try? decoder.decode(TaskEvent.self, from: Data(line)) else { continue }
            events.append(event)
        }
        return events
    }

    /// The slices being decoded beside each other, each put back at its own
    /// place so the file's order is the order that comes out.
    private final class DecodedPieces: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [[TaskEvent]]

        init(count: Int) {
            storage = Array(repeating: [], count: count)
        }

        func set(_ events: [TaskEvent], at index: Int) {
            lock.lock()
            storage[index] = events
            lock.unlock()
        }

        var all: [TaskEvent] {
            lock.lock()
            defer { lock.unlock() }
            return storage.flatMap { $0 }
        }
    }

    /// The events of one kind a saved conversation holds, read for a scan that
    /// must not keep the history: restoring the lineage between chats needs the
    /// events that opened another, and nothing else (`ChatRuntime.scanLineage`).
    /// Only a line that mentions the kind is decoded, so a history costs a
    /// pass over its bytes rather than an event in memory each. A line that
    /// does not decode is dropped, as `read` drops it: a scan that threw would
    /// take the whole launch with it over one damaged line.
    static func scan(_ kind: String, for id: UUID, in folder: URL) throws -> [TaskEvent] {
        let url = url(for: id, in: folder)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let needle = Data(kind.utf8)
        let decoder = JSONCoding.decoder()
        var events: [TaskEvent] = []
        // Read in windows rather than whole: a launch scans every chat whose
        // history is still on disk, and a history of tens of megabytes held in
        // memory for each of them is the memory the rest of the launch needed.
        let chunk: Int = 1 << 20
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var carry = Data()
        while true {
            try Task.checkCancellation()
            let piece = try handle.read(upToCount: chunk)
            guard let piece, !piece.isEmpty else { break }
            carry.append(piece)
            // Only whole lines are looked at; the rest waits for the next
            // window, since a line split in two would not decode.
            guard let lastBreak = carry.lastIndex(of: 0x0A) else { continue }
            let whole = carry[carry.startIndex ... lastBreak]
            carry = Data(carry[carry.index(after: lastBreak)...])
            for line in whole.split(separator: 0x0A, omittingEmptySubsequences: true) {
                guard line.range(of: needle) != nil else { continue }
                guard let event = try? decoder.decode(TaskEvent.self, from: Data(line)) else { continue }
                if event.kind == kind { events.append(event) }
            }
        }
        // A last line with no newline after it is the one a write cut short.
        if !carry.isEmpty, carry.range(of: needle) != nil,
           let event = try? decoder.decode(TaskEvent.self, from: carry), event.kind == kind
        {
            events.append(event)
        }
        return events
    }

    /// 派生的展示缓存：只存会话关联事件，不参与游标、审批或消息回放。
    /// 文件身份、大小或纳秒时间戳变化即失效，缓存损坏也只触发重新扫描。
    struct CachedScan {
        let events: [TaskEvent]
        let usedCache: Bool
    }

    private struct FileStamp: Codable, Equatable {
        let device: Int64
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let changedSeconds: Int64
        let changedNanoseconds: Int64

        init?(_ url: URL) {
            var value = stat()
            guard lstat(url.path, &value) == 0,
                  value.st_mode & S_IFMT == S_IFREG else { return nil }
            device = Int64(value.st_dev)
            inode = UInt64(value.st_ino)
            size = Int64(value.st_size)
            modifiedSeconds = Int64(value.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int64(value.st_mtimespec.tv_nsec)
            changedSeconds = Int64(value.st_ctimespec.tv_sec)
            changedNanoseconds = Int64(value.st_ctimespec.tv_nsec)
        }
    }

    private struct ScanCache: Codable {
        let version: Int
        let kind: String
        let stamp: FileStamp
        let events: [TaskEvent]
    }

    static func cachedScan(_ kind: String, for id: UUID, in folder: URL) throws -> CachedScan {
        let source = url(for: id, in: folder)
        let cache = folder.appendingPathComponent(id.uuidString + ".lineage-cache")
        guard let root = CanonicalPath.resolve(folder.path),
              CanonicalPath.resolve(source.path) == root + "/" + source.lastPathComponent,
              let stamp = FileStamp(source) else {
            return CachedScan(events: try scan(kind, for: id, in: folder), usedCache: false)
        }
        // persisted-read: 可重建的展示缓存，不是持久化会话或授权记录。
        if CanonicalPath.resolve(cache.path) == root + "/" + cache.lastPathComponent,
           let cacheStamp = FileStamp(cache), cacheStamp.size <= 2 * 1024 * 1024,
           let bytes = try? Data(contentsOf: cache),
           let saved = try? JSONCoding.decode(ScanCache.self, from: bytes),
           saved.version == 1, saved.kind == kind, saved.stamp == stamp,
           saved.events.allSatisfy({ $0.kind == kind }), FileStamp(source) == stamp {
            return CachedScan(events: saved.events, usedCache: true)
        }
        let events = try scan(kind, for: id, in: folder)
        try Task.checkCancellation()
        if FileStamp(source) == stamp,
           let bytes = try? JSONCoding.encode(ScanCache(version: 1, kind: kind, stamp: stamp, events: events)),
           bytes.count <= 2 * 1024 * 1024 {
            writeScanCache(bytes, to: cache, source: source, stamp: stamp, folder: folder, root: root)
        }
        return CachedScan(events: events, usedCache: false)
    }

    /// 原子写入权限为 0600 的缓存，绝不跟随缓存符号链接。
    private static func writeScanCache(
        _ bytes: Data,
        to cache: URL,
        source: URL,
        stamp: FileStamp,
        folder: URL,
        root: String,
    ) {
        var existing = stat()
        let absent = lstat(cache.path, &existing) != 0 && errno == ENOENT
        let regular = existing.st_mode & S_IFMT == S_IFREG
        guard absent || (regular && CanonicalPath.resolve(cache.path) == root + "/" + cache.lastPathComponent) else { return }
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).lineage-cache")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        guard descriptor >= 0 else { return }
        defer {
            close(descriptor)
            unlink(temporary.path)
        }
        let written = bytes.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return buffer.isEmpty }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(descriptor, base.advanced(by: offset), buffer.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard count > 0 else { return false }
                offset += count
            }
            return fsync(descriptor) == 0
        }
        guard written,
              CanonicalPath.resolve(temporary.path) == root + "/" + temporary.lastPathComponent,
              FileStamp(source) == stamp
        else { return }
        var latest = stat()
        let cacheAbsent = lstat(cache.path, &latest) != 0 && errno == ENOENT
        let cacheRegular = latest.st_mode & S_IFMT == S_IFREG
        guard cacheAbsent || (cacheRegular && CanonicalPath.resolve(cache.path) == root + "/" + cache.lastPathComponent),
              rename(temporary.path, cache.path) == 0 else { return }
    }

    /// Replaces the file with `events`, atomically: a compaction, a rewind or an
    /// edit rewrites the history, and a reader never sees it half written. No
    /// events leaves no file, rather than an empty one per conversation.
    static func write(_ events: [TaskEvent], for id: UUID, in folder: URL) throws {
        guard !events.isEmpty else {
            remove(id, in: folder)
            return
        }
        let encoder = JSONCoding.encoder()
        var data = Data()
        for event in events {
            data.append(try encoder.encode(event))
            data.append(0x0A)
        }
        let destination = url(for: id, in: folder)
        let temporary = folder.appendingPathComponent(".\(id.uuidString).events.\(UUID().uuidString)")
        guard FileManager.default.createFile(
            atPath: temporary.path,
            contents: data,
            attributes: [.posixPermissions: 0o600],
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary.path, destination.path) == 0 else {
            unlink(temporary.path)
            throw CocoaError(.fileWriteUnknown)
        }
        removeScanCache(for: id, in: folder)
    }

    /// Adds the events the conversation gained, one line each. The caller has
    /// already made sure they are not in the file (`holds(_:count:)`); this
    /// filters nothing, because a line's `seq` cannot say whether it is new.
    static func append(_ events: [TaskEvent], for id: UUID, in folder: URL) throws {
        guard !events.isEmpty else { return }
        let destination = url(for: id, in: folder)
        // A line the last write left half written would swallow this one.
        trimTornLine(destination)
        if !FileManager.default.fileExists(atPath: destination.path) {
            guard FileManager.default.createFile(
                atPath: destination.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600],
            ) else { throw CocoaError(.fileWriteUnknown) }
        }
        let encoder = JSONCoding.encoder()
        var data = Data()
        for event in events {
            data.append(try encoder.encode(event))
            data.append(0x0A)
        }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        removeScanCache(for: id, in: folder)
    }

    private static func removeScanCache(for id: UUID, in folder: URL) {
        let cache = folder.appendingPathComponent(id.uuidString + ".lineage-cache")
        guard let root = CanonicalPath.resolve(folder.path),
              CanonicalPath.resolve(cache.path) == root + "/" + cache.lastPathComponent
        else { return }
        unlink(cache.path)
    }

    /// Whether the file's last event is `events[count - 1]` — that is, whether
    /// the file holds exactly the `count` events the caller believes it does.
    ///
    /// Appending `events[count...]` is only right then. A save cut off before
    /// it wrote the head leaves the count behind the file, and appending from
    /// it wrote lines the file already held: a history grown to several copies
    /// of itself, which no longer decodes and left the conversation
    /// unopenable. `count` 0 asks whether the file holds nothing at all.
    static func holds(_ events: [TaskEvent], count: Int, for id: UUID, in folder: URL) -> Bool {
        let url = url(for: id, in: folder)
        guard count > 0 else {
            // No file at all is the empty history `count` 0 describes.
            guard FileManager.default.fileExists(atPath: url.path) else { return true }
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? Int
            else { return false }
            return size == 0
        }
        guard count <= events.count else { return false }
        return lastLine(of: url) == (try? JSONCoding.encoder().encode(events[count - 1]))
    }

    static func remove(_ id: UUID, in folder: URL) {
        unlink(url(for: id, in: folder).path)
        removeScanCache(for: id, in: folder)
    }

    /// The last line the file holds, as it was written — the bytes are what
    /// this compares, since a `TaskEvent` read back and encoded again is not
    /// guaranteed to be the same value (`Date` keeps sub-second time in memory
    /// and ISO 8601 does not).
    ///
    /// Read from the tail: a conversation's file can be tens of megabytes, and
    /// a save must not read all of it to find out whether its own count is
    /// still true.
    private static func lastLine(of url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return nil }
        // A line of a conversation's events is far shorter than this in the
        // overwhelming majority; a longer one is found by growing the window.
        let window: UInt64 = 64 * 1024
        var length = min(size, window)
        var data = Data()
        while true {
            guard (try? handle.seek(toOffset: size - length)) != nil,
                  let chunk = try? handle.read(upToCount: Int(length))
            else { return nil }
            data = chunk
            if data.lastIndex(of: 0x0A) != nil || length == size { break }
            length = min(size, length * 4)
        }
        // The trailing newline leaves an empty last line; the event is the one
        // before it, and the window may start mid-line.
        guard let line = data.split(separator: 0x0A, omittingEmptySubsequences: true).last else { return nil }
        return Data(line)
    }

    /// Cuts a last line with no newline after it, which the read drops anyway.
    private static func trimTornLine(_ url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return }
        do { try handle.seek(toOffset: size - 1) } catch { return }
        guard let last = try? handle.read(upToCount: 1), last == Data([0x0A]) else {
            // Find the last newline and cut the file there. Read from the tail,
            // growing the window, rather than the whole file: a conversation's
            // history is tens of megabytes, and this runs before every append.
            var length = min(size, 64 * 1024)
            while true {
                guard (try? handle.seek(toOffset: size - length)) != nil,
                      let chunk = try? handle.read(upToCount: Int(length))
                else { return }
                if let index = chunk.lastIndex(of: 0x0A) {
                    truncate(url.path, off_t(size - length + UInt64(index) + 1))
                    return
                }
                guard length < size else {
                    truncate(url.path, 0)
                    return
                }
                length = min(size, length * 4)
            }
        }
    }
}
