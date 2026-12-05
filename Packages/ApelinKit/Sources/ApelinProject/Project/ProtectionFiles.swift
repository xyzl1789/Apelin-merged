import ApelinCore
import Darwin
import Foundation

/// 保护输入按文件字节审批；不把文件缺失或读取失败降级为空摘要。
/// 逐级 openat 禁止链接，避免检查后路径被换成链接再读取项目外的文件。
public enum ProtectionFiles {
    public enum Kind: String, Sendable {
        case objcHeaderMap, clangPassPlugins, swiftPassPlugins
    }

    public struct Reference: Sendable {
        public var kind: Kind
        public var path: String
        public var field: String

        public var maximumByteCount: Int { kind == .objcHeaderMap ? 2 << 20 : 64 << 20 }
    }

    public static func references(_ options: ProjectDocument.Obfuscation?) -> [Reference] {
        var out: [Reference] = []
        if let path = options?.objcHeaderMap {
            out.append(Reference(kind: .objcHeaderMap, path: path, field: "objcHeaderMap"))
        }
        for (kind, paths) in [(Kind.clangPassPlugins, options?.clangPassPlugins ?? []),
                              (Kind.swiftPassPlugins, options?.swiftPassPlugins ?? [])] {
            for (index, path) in paths.enumerated() {
                out.append(Reference(kind: kind, path: path, field: "\(kind.rawValue)/\(index)"))
            }
        }
        return out
    }

    /// 从已经过严格模式校验的原始 JSON 取文件，保持两个配置的审批范围一致。
    public static func references(in document: JSONDocument) -> [Reference] {
        var out: [Reference] = []
        for name in ["Debug", "Release"] {
            guard let options = document["configurations"]?[name]?["obfuscation"] else { continue }
            if let path = options["objcHeaderMap"]?.stringValue {
                out.append(Reference(kind: .objcHeaderMap, path: path, field: "objcHeaderMap"))
            }
            for kind in [Kind.clangPassPlugins, .swiftPassPlugins] {
                for (index, value) in (options[kind.rawValue]?.arrayValue ?? []).enumerated() {
                    if let path = value.stringValue {
                        out.append(Reference(kind: kind, path: path, field: "\(kind.rawValue)/\(index)"))
                    }
                }
            }
        }
        return out
    }

    /// CLT 版本不是 Swift 版本；未知版本不能推断支持 -load-pass-plugin。
    public static func supportsSwiftPassPlugins(version: String?) -> Bool {
        guard let version, !version.isEmpty,
              version.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && $0.utf8.allSatisfy { (48 ... 57).contains($0) }
              })
        else { return false }
        return version.compare("6.0", options: .numeric) != .orderedAscending
    }

    public static func read(_ reference: Reference, in root: URL) throws -> Data {
        try read(reference.path, in: root, maximumByteCount: reference.maximumByteCount)
    }

    public static func read(_ path: String, in root: URL, maximumByteCount: Int = 64 << 20) throws -> Data {
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard maximumByteCount >= 0, maximumByteCount < Int.max, !CanonicalPath.containsNUL(path),
              !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { throw ProjectFiles.Refused(description: "保护输入必须使用项目内的规范相对路径：\(path)") }
        _ = try ProjectFiles.resolve(path, in: root)
        guard let canonicalRoot = CanonicalPath.resolve(root.path) else {
            throw ProjectFiles.Refused(description: "项目目录无法规范化")
        }
        var directory = open(canonicalRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw ProjectFiles.Refused(description: "无法打开项目目录") }
        defer { close(directory) }
        for component in components.dropLast() {
            let next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw ProjectFiles.Refused(description: "保护输入目录不可读取或含链接：\(path)") }
            close(directory)
            directory = next
        }
        guard let name = components.last else { throw ProjectFiles.Refused(description: "保护输入路径为空") }
        let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw ProjectFiles.Refused(description: "保护输入不可读取或是链接：\(path)") }
        defer { close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_size >= 0, before.st_size <= Int64(maximumByteCount)
        else { throw ProjectFiles.Refused(description: "保护输入不是有界普通文件：\(path)") }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let capacity = min(buffer.count, maximumByteCount - data.count + 1)
            let count = Darwin.read(descriptor, &buffer, capacity)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw ProjectFiles.Refused(description: "保护输入读取失败：\(path)") }
            if count == 0 { break }
            guard count <= maximumByteCount - data.count else {
                throw ProjectFiles.Refused(description: "保护输入超过大小限制：\(path)")
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        var after = stat()
        guard fstat(descriptor, &after) == 0, before.st_size == after.st_size,
              data.count == Int(after.st_size),
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
        else { throw ProjectFiles.Refused(description: "保护输入在读取期间发生变化：\(path)") }
        return data
    }
}
