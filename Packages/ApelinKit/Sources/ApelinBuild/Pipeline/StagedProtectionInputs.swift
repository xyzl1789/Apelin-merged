import ApelinCore
import ApelinMachO
import ApelinProject
import Foundation

/// 外部保护输入在任何构建步骤启动前固定；编译器绝不直接加载项目内的插件路径。
/// 这是经审批文件的快照，不是对获准执行的本地插件代码建立沙盒。
struct StagedProtectionInputs {
    private(set) var objcHeaderMap: String?
    private var headerDirectory: String?
    private(set) var clangPassPlugins: [String] = []
    private(set) var swiftPassPlugins: [String] = []
    private(set) var cacheValue: JSONDocument = .array([])

    init() {}

    /// 插件可读取任意外部状态，映射头也可包含其他头；不能把文件摘要当作完整依赖集。
    /// 有外部保护输入时保守地不恢复、不保存编译缓存；未配置时行为不变。
    var allowsCacheReuse: Bool {
        objcHeaderMap == nil && clangPassPlugins.isEmpty && swiftPassPlugins.isEmpty
    }

    func clangFlags(for language: SourceLanguage) -> [String] {
        var out = clangPassPlugins.map { "-fpass-plugin=" + $0 }
        if language.isObjC, let objcHeaderMap {
            out += ["-include", objcHeaderMap]
            if let headerDirectory { out += ["-iquote", headerDirectory] }
        }
        return out
    }

    var swiftFlags: [String] { swiftPassPlugins.map { "-load-pass-plugin=" + $0 } }

    static func prepare(_ inputs: BuildInputs) throws -> StagedProtectionInputs {
        let options = inputs.project.configuration(inputs.configuration).obfuscation
        let references = ProtectionFiles.references(options)
        guard !references.isEmpty else { return StagedProtectionInputs() }
        if !(options?.swiftPassPlugins ?? []).isEmpty,
           !ProtectionFiles.supportsSwiftPassPlugins(version: inputs.toolchain.swiftRequirements?.version)
        {
            throw BuildFailure("Swift pass 插件要求工具链明确登记 Swift 6.0 或更新版本")
        }
        let directory = inputs.workDirectory.appendingPathComponent("protection-inputs-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var out = StagedProtectionInputs()
        var staged: [String: String] = [:]
        var identities: [JSONDocument] = []
        for (index, reference) in references.enumerated() {
            let data = try ProtectionFiles.read(reference, in: inputs.projectRoot)
            let digest = CanonicalJSON.sha256Tag(data)
            guard inputs.checkedFiles?[reference.path] == digest else {
                throw BuildFailure("保护输入未经检查，或在审批后发生变化：\(reference.path)")
            }
            if reference.kind == .objcHeaderMap {
                guard String(data: data, encoding: .utf8) != nil, !data.contains(0) else {
                    throw BuildFailure("Objective-C 映射头必须是不含 NUL 的 UTF-8 文本：\(reference.path)")
                }
            } else {
                try validatePlugin(data, path: reference.path)
            }
            let path: String
            if let existing = staged[reference.path] {
                path = existing
            } else {
                let name = (reference.path as NSString).lastPathComponent
                let target = directory.appendingPathComponent("\(index)-" + name)
                try data.write(to: target, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: target.path)
                staged[reference.path] = target.path
                path = target.path
            }
            switch reference.kind {
            case .objcHeaderMap:
                out.objcHeaderMap = path
                let parent = (reference.path as NSString).deletingLastPathComponent
                out.headerDirectory = parent.isEmpty ? inputs.projectRoot.path
                    : try ProjectFiles.resolve(parent, in: inputs.projectRoot)
            case .clangPassPlugins: out.clangPassPlugins.append(path)
            case .swiftPassPlugins: out.swiftPassPlugins.append(path)
            }
            identities.append(.array([.string(reference.kind.rawValue), .string(reference.path), .string(digest)]))
        }
        out.cacheValue = .array(identities)
        return out
    }

    /// 只检查字节，不 dlopen、不试跑。平台、签名信任及 LLVM ABI 最终由真实编译器拒绝或接受。
    /// 暂只允许自包含插件和系统库依赖；相对依赖的字节未获审批，不能从原项目目录补找。
    static func validatePlugin(_ data: Data, path: String) throws {
        let image = try MachOImage(data: data)
        guard !image.slices.isEmpty else { throw BuildFailure("编译插件没有 Mach-O 架构：\(path)") }
        for slice in image.slices {
            guard slice.fileType == .dynamicLibrary, !slice.isEncrypted, slice.isCodeSigned else {
                throw BuildFailure("编译插件必须是未加密且携带签名的 Mach-O 动态库：\(path)")
            }
            for dependency in slice.linkedLibraries {
                let parts = dependency.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
                guard dependency.hasPrefix("/usr/lib/") || dependency.hasPrefix("/System/Library/"),
                      parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
                else { throw BuildFailure("编译插件暂不支持非系统或相对动态依赖：\(path) → \(dependency)") }
            }
        }
    }
}
