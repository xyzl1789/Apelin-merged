import CryptoKit
import Foundation

/// 按清单校验完整文件；仅在内存中还原 RootHide 运行标记及库的重签名。
/// 重建后的整个文件仍须匹配原 SHA-256，不改写安装文件或清单。
func matchesToolchainDigest(_ file: URL, expected: String) throws -> Bool {
    if try digestFile(file) == expected {
        return true
    }
    let data = try Data(contentsOf: file, options: .mappedIfSafe)
    try Task.checkCancellation()
    let unbranded = try? removingRuntimeBrand(from: data)
    if let unbranded, sha256(unbranded) == expected {
        return true
    }
    try Task.checkCancellation()
    let original = try? restoringLibrarySignature(of: unbranded ?? data, identifier: file.lastPathComponent)
    try Task.checkCancellation()
    guard let original else { return false }
    return sha256(original) == expected
}

/// 仅接受当前签名仍覆盖每页内容的薄库；可执行文件的权限不能通过重签兼容放行。
func restoringLibrarySignature(of data: Data, identifier: String) throws -> Data {
    var image = try MachOImage(data)
    guard image.bytes.count == data.count, [6, 8].contains(image.fileType) else {
        throw ToolchainFailure("只有薄动态库或模块库可以还原重签名")
    }
    let seal = try SealedPages(image)
    for page in 0 ..< seal.count {
        try Task.checkCancellation()
        let hash = seal.hashes + page * 32
        let range = page * 4096 ..< min((page + 1) * 4096, seal.codeEnd)
        guard data.subdata(in: hash ..< hash + 32) == Data(SHA256.hash(data: data.subdata(in: range))) else {
            throw ToolchainFailure("库的签名与文件内容不一致")
        }
    }
    return try image.signed(identifier: identifier)
}

/// 只接受单个 SHA-256、4 KB 分页的 CodeDirectory，并验证每个偏移边界。
private struct SealedPages {
    let directory: Int
    let hashes: Int
    let count: Int
    let codeEnd: Int

    init(_ image: MachOImage) throws {
        let data = image.bytes
        let signatures = image.commands.filter { $0.kind == 0x1D }
        guard signatures.count == 1, let command = signatures.first else {
            throw ToolchainFailure("文件必须只有一个签名")
        }
        let signature = try Int(command.bytes.number(8, as: UInt32.self))
        let size = try Int(command.bytes.number(12, as: UInt32.self))
        guard signature >= 4096, size == data.count - signature,
              try data.number(signature, as: UInt32.self, big: true) == 0xFADE_0CC0
        else { throw ToolchainFailure("无效的运行签名") }
        let length = try Int(data.number(signature + 4, as: UInt32.self, big: true))
        let blobs = try Int(data.number(signature + 8, as: UInt32.self, big: true))
        guard length >= 12, length <= size, blobs <= (length - 12) / 8 else {
            throw ToolchainFailure("无效的运行签名索引")
        }
        var directories: [Int] = []
        for index in 0 ..< blobs {
            let entry = signature + 12 + index * 8
            guard try data.number(entry, as: UInt32.self, big: true) == 0 else { continue }
            let relative = try Int(data.number(entry + 4, as: UInt32.self, big: true))
            guard relative >= 12 + blobs * 8, relative <= length - 44 else {
                throw ToolchainFailure("无效的运行代码目录")
            }
            directories.append(signature + relative)
        }
        guard directories.count == 1, let directory = directories.first,
              try data.number(directory, as: UInt32.self, big: true) == 0xFADE_0C02,
              data.subdata(in: directory + 36 ..< directory + 40) == Data([32, 2, 0, 12]),
              try data.number(directory + 32, as: UInt32.self, big: true) == UInt32(signature)
        else { throw ToolchainFailure("不支持的运行代码目录") }
        let directoryLength = try Int(data.number(directory + 4, as: UInt32.self, big: true))
        let start = try Int(data.number(directory + 16, as: UInt32.self, big: true))
        let slots = try Int(data.number(directory + 28, as: UInt32.self, big: true))
        guard directoryLength >= 44, directoryLength <= signature + length - directory,
              start >= 44, start <= directoryLength - 32,
              slots == (signature + 4095) / 4096, slots <= (directoryLength - start) / 32
        else { throw ToolchainFailure("无效的运行分页摘要") }
        self.directory = directory
        hashes = directory + start
        count = slots
        codeEnd = signature
    }
}

/// Only the thin arm64, SHA-256/4 KB signature our retargeter writes is
/// accepted. A malformed mark or signature is a mismatch, not a reason to
/// relax the comparison. This restores bytes in memory only.
func removingRuntimeBrand(from data: Data) throws -> Data {
    let image = try MachOImage(data)
    guard image.bytes.count == data.count else { throw ToolchainFailure("Runtime brand needs a thin image") }
    var marks: [Int] = []
    var offset = 32
    for command in image.commands {
        defer { offset += command.bytes.count }
        guard command.kind == 0x19,
              try command.bytes.fixedString(8 ..< 24) == "__TEXT"
        else { continue }
        let count = try Int(command.bytes.number(64, as: UInt32.self))
        for index in 0 ..< count {
            let section = 72 + index * 80
            guard try command.bytes.fixedString(section ..< section + 16) == "__text",
                  command.bytes.subdata(in: section + 16 ..< section + 24) == Data("__TEXT\0\0".utf8)
            else { continue }
            let mark = command.bytes.subdata(in: section + 24 ..< section + 32)
            guard mark.contains(where: { $0 != 0 }), mark.reduce(UInt8(0), ^) == 0 else { continue }
            marks.append(offset + section + 24)
        }
    }
    guard marks.count == 1, let mark = marks.first, mark + 8 <= 4096 else {
        throw ToolchainFailure("No valid runtime brand")
    }
    let seal = try SealedPages(image)
    let flags = try data.number(seal.directory + 12, as: UInt32.self, big: true)
    // RootHide 可能保留原标志 0；是否设置 CS_ADHOC 不改变还原后的整文件摘要要求。
    guard flags == 0 || flags == 2 else {
        throw ToolchainFailure("不支持的运行代码目录")
    }
    let firstHash = seal.hashes
    guard data.subdata(in: firstHash ..< firstHash + 32) == Data(SHA256.hash(data: data.prefix(4096))) else {
        throw ToolchainFailure("Runtime brand has an invalid page signature")
    }
    var original = data
    original.replaceSubrange(mark ..< mark + 8, with: Data(count: 8))
    original.put(UInt32(0), at: seal.directory + 12)
    original.replaceSubrange(firstHash ..< firstHash + 32, with: Data(SHA256.hash(data: original.prefix(4096))))
    return original
}
