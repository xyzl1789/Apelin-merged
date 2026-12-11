import CToolchainSystem
import Darwin
import Foundation

/// 仅按需下载 NDK ZIP 中的 arm64-v8a 工具链条目，避免完整拉取约 800 MB 的主机工具。
public enum AndroidRemoteZip {
    private static let maximumEntryBytes = 512 * 1024 * 1024

    public struct Entry: Sendable {
        public let name: String
        public let relativePath: String
        public let compressionMethod: UInt16
        public let crc32: UInt32
        public let compressedSize: UInt32
        public let uncompressedSize: UInt32
        public let externalAttributes: UInt32
        public let localHeaderOffset: UInt64
    }

    public struct Batch: Sendable {
        public let start: UInt64
        public let end: UInt64
        public let entries: [Entry]
    }

    public static func parseEOCD(tail: Data) throws -> (cdOffset: UInt64, cdSize: UInt64, entryCount: UInt16) {
        guard tail.count >= 4 else { throw ToolchainFailure("ZIP 目录尾记录无效") }
        for start in stride(from: tail.count - 4, through: 0, by: -1) {
            guard readU32(tail, start) == 0x0605_4B50, start + 22 <= tail.count else { continue }
            let commentLength = Int(readU16(tail, start + 20))
            guard start + 22 + commentLength == tail.count else { continue }
            let disk = readU16(tail, start + 4)
            let directoryDisk = readU16(tail, start + 6)
            let diskEntryCount = readU16(tail, start + 8)
            let entryCount = readU16(tail, start + 10)
            let size32 = readU32(tail, start + 12)
            let offset32 = readU32(tail, start + 16)
            guard disk == 0, directoryDisk == 0, diskEntryCount == entryCount,
                  diskEntryCount != UInt16.max, entryCount != UInt16.max,
                  size32 != UInt32.max, offset32 != UInt32.max else { continue }
            let size = UInt64(size32)
            let offset = UInt64(offset32)
            guard entryCount > 0, size > 0, offset <= UInt64.max - size else { continue }
            return (offset, size, entryCount)
        }
        throw ToolchainFailure("ZIP 目录尾记录无效、不完整或使用了不支持的 ZIP 格式")
    }

    public static func parseCentralDirectory(
        _ data: Data,
        expectedEntryCount: UInt16? = nil,
        filter: (String) -> Bool
    ) throws -> [Entry] {
        var position = 0
        var parsedCount = 0
        var entries: [Entry] = []
        var seen = Set<String>()
        while position < data.count {
            guard position + 46 <= data.count, readU32(data, position) == 0x0201_4B50 else {
                throw ToolchainFailure("ZIP 中央目录条目损坏")
            }
            let flags = readU16(data, position + 8)
            let method = readU16(data, position + 10)
            let crc = readU32(data, position + 16)
            let compressed = readU32(data, position + 20)
            let uncompressed = readU32(data, position + 24)
            let nameLength = Int(readU16(data, position + 28))
            let extraLength = Int(readU16(data, position + 30))
            let commentLength = Int(readU16(data, position + 32))
            let attributes = readU32(data, position + 38)
            let localOffset32 = readU32(data, position + 42)
            let nameStart = position + 46
            let end = nameStart + nameLength + extraLength + commentLength
            guard end <= data.count else { throw ToolchainFailure("ZIP 中央目录被截断") }
            guard let name = String(data: data[nameStart ..< nameStart + nameLength], encoding: .utf8) else {
                throw ToolchainFailure("NDK ZIP 条目名称无效")
            }
            parsedCount += 1
            position = end
            guard filter(name) else { continue }
            guard flags & 0x2041 == 0,
                  compressed != UInt32.max, uncompressed != UInt32.max, localOffset32 != UInt32.max,
                  UInt64(compressed) <= UInt64(Self.maximumEntryBytes),
                  UInt64(uncompressed) <= UInt64(Self.maximumEntryBytes) else {
                throw ToolchainFailure("NDK ZIP 条目加密、过大或使用了不支持的 ZIP64 格式")
            }
            guard method == 0 || method == 8 else {
                throw ToolchainFailure("NDK ZIP 使用了不支持的压缩方法")
            }
            let pieces = name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard pieces.count >= 2, !name.hasPrefix("/"), !name.contains("\\"),
                  !name.utf8.contains(0), !pieces.contains("."), !pieces.contains(".."),
                  pieces.allSatisfy({ !$0.isEmpty }) else {
                throw ToolchainFailure("拒绝不安全的 NDK ZIP 路径")
            }
            let relative = pieces.dropFirst().joined(separator: "/")
            guard !relative.isEmpty, seen.insert(relative).inserted else {
                throw ToolchainFailure("NDK ZIP 路径为空或重复")
            }
            entries.append(Entry(
                name: name, relativePath: relative, compressionMethod: method, crc32: crc,
                compressedSize: compressed, uncompressedSize: uncompressed,
                externalAttributes: attributes, localHeaderOffset: UInt64(localOffset32)
            ))
        }
        if let expectedEntryCount, parsedCount != Int(expectedEntryCount) {
            throw ToolchainFailure("ZIP 中央目录条目数量与尾记录不一致")
        }
        return entries.sorted { $0.localHeaderOffset < $1.localHeaderOffset }
    }

    public static func coalesceBatches(
        entries: [Entry], archiveTotalSize: UInt64, maxGap: UInt64 = 256 * 1024,
        maxBatchBytes: UInt64 = 12 * 1024 * 1024
    ) -> [Batch] {
        guard archiveTotalSize > 0 else { return [] }
        var batches: [Batch] = []
        var current: [Entry] = []
        var start: UInt64 = 0
        var end: UInt64 = 0
        for entry in entries.sorted(by: { $0.localHeaderOffset < $1.localHeaderOffset }) {
            let entryStart = entry.localHeaderOffset
            // ZIP local filenames and extra fields are each UInt16-sized. The
            // central directory does not reveal the local extra-field length,
            // so cover its maximum and avoid truncating a selected payload.
            let maximumLocalHeader = UInt64(30) + UInt64(UInt16.max) * 2
            let (payloadEnd, overflow) = entryStart.addingReportingOverflow(maximumLocalHeader + UInt64(entry.compressedSize))
            guard !overflow, entryStart < archiveTotalSize else { continue }
            let entryEnd = min(payloadEnd, archiveTotalSize - 1)
            if current.isEmpty {
                current = [entry]; start = entryStart; end = entryEnd
            } else {
                let gap = entryStart > end ? entryStart - end : 0
                if gap <= maxGap, max(end, entryEnd) - start <= maxBatchBytes {
                    current.append(entry); end = max(end, entryEnd)
                } else {
                    batches.append(Batch(start: start, end: end, entries: current))
                    current = [entry]; start = entryStart; end = entryEnd
                }
            }
        }
        if !current.isEmpty { batches.append(Batch(start: start, end: end, entries: current)) }
        return batches
    }

    public static func extractBatch(_ batch: Batch, data: Data, into destination: URL) throws {
        let root = destination.standardizedFileURL
        var symlinks: [(URL, String)] = []
        for entry in batch.entries {
            let relative = entry.relativePath
            guard relative.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                throw ToolchainFailure("NDK ZIP 包含越界路径")
            }
            let offset64 = entry.localHeaderOffset >= batch.start ? entry.localHeaderOffset - batch.start : UInt64.max
            guard offset64 <= UInt64(Int.max), data.count >= 30 else { throw ToolchainFailure("NDK ZIP 偏移越界") }
            let offset = Int(offset64)
            guard offset <= data.count - 30, readU32(data, offset) == 0x0403_4B50 else {
                throw ToolchainFailure("NDK ZIP 本地头无效：\(relative)")
            }
            let localFlags = readU16(data, offset + 6)
            let localMethod = readU16(data, offset + 8)
            let nameLength = Int(readU16(data, offset + 26))
            let extraLength = Int(readU16(data, offset + 28))
            let localNameStart = offset + 30
            let payloadStart = localNameStart + nameLength + extraLength
            guard localFlags & 0x2041 == 0, localMethod == entry.compressionMethod,
                  payloadStart <= data.count,
                  data[localNameStart ..< localNameStart + nameLength].elementsEqual(entry.name.utf8) else {
                throw ToolchainFailure("NDK ZIP 本地头与中央目录不一致：\(relative)")
            }
            let (payloadEnd, overflow) = payloadStart.addingReportingOverflow(Int(entry.compressedSize))
            guard !overflow, payloadStart <= data.count, payloadEnd <= data.count else {
                throw ToolchainFailure("NDK ZIP 数据段不完整：\(relative)")
            }
            let compressed = Data(data[payloadStart ..< payloadEnd])
            let payload: Data
            switch entry.compressionMethod {
            case 0: payload = compressed
            case 8: payload = try inflateRaw(compressed, expected: Int(entry.uncompressedSize))
            default: throw ToolchainFailure("不支持 NDK ZIP 压缩方法 \(entry.compressionMethod)")
            }
            guard payload.count == Int(entry.uncompressedSize), checksum(payload) == entry.crc32 else {
                throw ToolchainFailure("NDK ZIP 校验失败：\(relative)")
            }
            let target = root.appendingPathComponent(relative)
            try makeSafeParents(target.deletingLastPathComponent(), root: root)
            let mode = entry.externalAttributes >> 16
            if mode & 0o170000 == 0o120000 {
                let linkTarget = String(decoding: payload, as: UTF8.self)
                guard safeLink(linkTarget, from: relative) else { throw ToolchainFailure("NDK ZIP 符号链接越界") }
                symlinks.append((target, linkTarget))
            } else {
                if mode & 0o170000 == 0o040000 {
                    try createDirectory(target, root: root)
                } else {
                    guard mode & 0o170000 == 0 || mode & 0o170000 == 0o100000 else {
                        throw ToolchainFailure("NDK ZIP 含不支持的特殊文件：\(relative)")
                    }
                    let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t((mode & 0o777) == 0 ? 0o644 : mode & 0o777))
                    guard fd >= 0 else { throw ToolchainFailure("无法安全写入 NDK 文件：\(relative)") }
                    defer { close(fd) }
                    try writeAll(payload, to: fd)
                    if mode & 0o111 != 0 { chmod(target.path, mode_t(mode & 0o777)) }
                }
            }
        }
        for (target, linkTarget) in symlinks {
            try makeSafeParents(target.deletingLastPathComponent(), root: root)
            guard symlink(linkTarget, target.path) == 0 else { throw ToolchainFailure("无法创建 NDK 符号链接") }
        }
    }

    private static func createDirectory(_ directory: URL, root: URL) throws {
        try makeSafeParents(directory, root: root)
        var metadata = stat()
        if lstat(directory.path, &metadata) == 0 {
            guard metadata.st_mode & S_IFMT == S_IFDIR else { throw ToolchainFailure("NDK ZIP 目录与文件冲突") }
        } else if mkdir(directory.path, 0o755) != 0, errno != EEXIST {
            throw ToolchainFailure("无法创建 NDK 目录")
        }
    }

    private static func makeSafeParents(_ directory: URL, root: URL) throws {
        let rootPath = root.standardizedFileURL.path
        let directoryPath = directory.standardizedFileURL.path
        guard directoryPath == rootPath || directoryPath.hasPrefix(rootPath + "/") else {
            throw ToolchainFailure("NDK ZIP 目标越出安装目录")
        }
        let relative = String(directoryPath.dropFirst(rootPath.count)).split(separator: "/")
        var current = root
        for part in relative {
            current.appendPathComponent(String(part), isDirectory: true)
            var metadata = stat()
            if lstat(current.path, &metadata) == 0 {
                guard metadata.st_mode & S_IFMT == S_IFDIR else { throw ToolchainFailure("拒绝穿过 NDK ZIP 符号链接") }
            } else if mkdir(current.path, 0o755) != 0, errno != EEXIST {
                throw ToolchainFailure("无法创建 NDK 父目录")
            }
        }
    }

    private static func safeLink(_ target: String, from relative: String) -> Bool {
        guard !target.isEmpty, !target.hasPrefix("/"), !target.contains("\\"), !target.utf8.contains(0) else { return false }
        var stack = Array(relative.split(separator: "/").dropLast().map(String.init))
        for part in target.split(separator: "/", omittingEmptySubsequences: false) {
            if part.isEmpty || part == "." { continue }
            if part == ".." { guard !stack.isEmpty else { return false }; stack.removeLast() }
            else { stack.append(String(part)) }
        }
        return !stack.isEmpty
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard var pointer = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var remaining = bytes.count
            while remaining > 0 {
                let written = Darwin.write(fd, pointer, remaining)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw ToolchainFailure("写入 NDK 文件失败") }
                pointer = pointer.advanced(by: written)
                remaining -= written
            }
        }
    }

    private static func inflateRaw(_ input: Data, expected: Int) throws -> Data {
        guard expected >= 0, expected <= Self.maximumEntryBytes else { throw ToolchainFailure("NDK ZIP 解压尺寸越界") }
        var stream = z_stream()
        let status = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else { throw ToolchainFailure("zlib 初始化失败") }
        defer { inflateEnd(&stream) }
        var result = Data(count: max(expected, 1))
        let outputCapacity = result.count
        let inflateStatus = try input.withUnsafeBytes { source -> Int32 in
            guard let source = source.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
            stream.next_in = UnsafeMutablePointer(mutating: source)
            stream.avail_in = uInt(input.count)
            return result.withUnsafeMutableBytes { target in
                guard let target = target.bindMemory(to: Bytef.self).baseAddress else { return Z_MEM_ERROR }
                stream.next_out = target
                stream.avail_out = uInt(outputCapacity)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard inflateStatus == Z_STREAM_END, Int(stream.total_out) == expected else {
            throw ToolchainFailure("NDK ZIP 解压失败")
        }
        result.count = expected
        return result
    }

    private static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { bytes in
            guard let pointer = bytes.bindMemory(to: Bytef.self).baseAddress else { return 0 }
            return UInt32(CToolchainSystem.crc32(0, pointer, uInt(data.count)))
        }
    }

    private static func readU16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[data.startIndex + offset]) | (UInt16(data[data.startIndex + offset + 1]) << 8)
    }

    private static func readU32(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[data.startIndex + offset]) | (UInt32(data[data.startIndex + offset + 1]) << 8)
            | (UInt32(data[data.startIndex + offset + 2]) << 16) | (UInt32(data[data.startIndex + offset + 3]) << 24)
    }
}
