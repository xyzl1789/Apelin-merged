import ApelinCore
import ApelinProject
import Foundation

/// 映射在所有步骤前生成一次，所有产物／架构共用；审计表留在构建目录，绝不作为资源打包。
/// 当前拒绝 Swift 混编、生成源码脚本和外部映射叠加，不能悄悄生成 ABI 不一致的产物。
struct StagedObjCRename {
    let headerPath: String
    let auditPath: String
    let mapping: ObjCAutoRename.Mapping
    private let snapshots: [String: String]
    private let projectRoot: URL
    private let resourcePatterns: [String]

    static func prepare(_ inputs: BuildInputs, supportIncludes: [String], cancelled: () -> Bool) throws -> StagedObjCRename? {
        let options = inputs.project.configuration(inputs.configuration).obfuscation
        guard options?.autoObjCRename == true else { return nil }
        guard options?.objcHeaderMap == nil else { throw BuildFailure("自动改名不能叠加手工映射头；请只选择一种映射方式。") }
        guard !BasicProtection.hasUnscannedRenameFlags(inputs.project, configuration: inputs.project.configuration(inputs.configuration)) else {
            throw BuildFailure("自动改名不能覆盖原始编译标志改变的头文件搜索与预处理范围；请使用已声明的目录及宏定义。")
        }
        guard !inputs.project.build.steps.contains(where: { if case .script = $0 { return true }; return false }) else {
            throw BuildFailure("自动改名暂不支持构建脚本生成源码；不能在扫描后增加或改变声明。")
        }
        var implementations: Set<String> = []
        var hasSwift = !(inputs.project.swiftModules ?? []).isEmpty
        for product in inputs.project.products {
            for source in try ProjectGlob.expand(product.sources, in: inputs.projectRoot) {
                let language = SourceLanguage(path: source.relative)
                if language?.isObjC == true { implementations.insert(source.relative) }
                hasSwift = hasSwift || language == .swift
            }
        }
        guard !hasSwift else { throw BuildFailure("自动 Objective-C 改名暂不支持 Swift 混编或 Swift 模块；未验证的桥接接口不能自动改名。") }
        guard !implementations.isEmpty else { throw BuildFailure("自动改名需要 Objective-C 或 Objective-C++ 源码。") }
        guard let projectPath = CanonicalPath.resolve(inputs.projectRoot.path),
              let workPath = CanonicalPath.resolve(inputs.workDirectory.path),
              !CanonicalPath.isCanonical(workPath, inside: projectPath)
        else { throw BuildFailure("自动改名审计表必须写入项目以外的独立构建目录。") }

        var paths = Set(try enumerate(inputs.projectRoot, extensions: sourceExtensions, limit: 10000, cancelled: cancelled))
        var metadata: Set<String> = []
        for product in inputs.project.products {
            if let info = product.infoPlist { metadata.insert(info) }
            for file in try ProjectGlob.expand(product.resources ?? [], in: inputs.projectRoot) { metadata.insert(file.relative) }
        }
        for entry in inputs.project.package.layout {
            if let file = entry.file { metadata.insert(file) }
        }
        // 未打包的 plist 也可能由源码在运行时读取，不只保护少量预设键。
        metadata.formUnion(try enumerate(inputs.projectRoot, extensions: ["plist", "json", "xib", "storyboard", "nib"], limit: 10000, cancelled: cancelled))
        metadata.remove(ProjectStore.projectFileName)
        paths.formUnion(metadata)
        guard implementations.isSubset(of: paths) else { throw BuildFailure("自动改名的源码扫描范围不完整。") }
        var files: [ObjCAutoRename.Input] = []
        var snapshots: [String: String] = [:]
        var total = 0
        func appendDecoded(_ value: Any, path: String) throws {
            let data = Data((try strings(value)).utf8)
            total += data.count
            guard total <= 64 << 20 else { throw BuildFailure("自动改名扫描与解码合计超过 64 MiB。") }
            files.append(.init(path: path + "（解码）", data: data, role: .metadata))
        }
        for path in paths.sorted() {
            if cancelled() { throw BuildCancelled() }
            let data = try ProtectionFiles.read(path, in: inputs.projectRoot, maximumByteCount: 8 << 20)
            total += data.count
            guard total <= 64 << 20 else { throw BuildFailure("自动改名项目扫描超过 64 MiB，不能使用不完整排除集继续构建。") }
            snapshots[path] = CanonicalJSON.sha256Tag(data)
            let ext = (path as NSString).pathExtension.lowercased()
            let role: ObjCAutoRename.Role = implementations.contains(path) ? .implementation
                : headerExtensions.contains(ext) ? .header : .otherSource
            files.append(.init(path: path, data: data, role: metadata.contains(path) ? .metadata : role))
            if metadata.contains(path) {
                // plist／JSON 解码后的转义、键、值全部保护；不只识别场景委托这几个键。
                if ext == "plist" {
                    let value = try PropertyListSerialization.propertyList(from: data, format: nil)
                    try appendDecoded(value, path: path)
                } else if ext == "json" {
                    let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                    try appendDecoded(value, path: path)
                } else if ["nib", "xib", "storyboard"].contains(ext) {
                    throw BuildFailure("自动改名暂不支持归档界面资源：\(path)；不能漏掉归档里的类与 action。")
                }
            }
        }
        let configuration = inputs.project.configuration(inputs.configuration)
        let defines = (configuration.defines ?? [:]).sorted { $0.key < $1.key }
            .map { "#define \($0.key) \($0.value)" }.joined(separator: "\n")
        files.append(.init(path: "（构建宏定义）", data: Data(defines.utf8), role: .header))
        let injected = inputs.project.products.map(\.name) + [inputs.project.package.id, inputs.project.package.version, inputs.buildID]
        files.append(.init(path: "（构建标识）", data: Data(injected.joined(separator: "\n").utf8), role: .metadata))
        var analysis = try ObjCAutoRename.analyze(files, excludes: options?.objcExclude ?? [], hasSwift: hasSwift)
        if let filter = inputs.project.package.tweakFilter {
            for name in filter.classes ?? [] { analysis.protected.formUnion(ObjCAutoRename.identifiers(in: Data(name.utf8))) }
        }
        // 先收集候选，再逐文件筛掉 SDK 和扩展声明；不信任可能过期的 SDK 名称缓存。
        var externalBytes = 0
        var externalCount = 0
        let sdkRoot = URL(fileURLWithPath: inputs.sdk.path)
        let roots = [(sdkRoot, true)] + supportIncludes.map { (URL(fileURLWithPath: $0), false) }
        for (directory, sdkAliases) in roots {
            for path in try enumerate(directory, extensions: headerExtensions.union(["inc", "def", "modulemap"]), limit: 50000,
                                      allowSDKAliases: sdkAliases, scanExtensionless: true, cancelled: cancelled) {
                if cancelled() { throw BuildCancelled() }
                let data = try ProtectionFiles.read(path, in: directory, maximumByteCount: 8 << 20)
                externalBytes += data.count; externalCount += 1
                guard externalBytes <= 512 << 20, externalCount <= 50000 else {
                    throw BuildFailure("SDK／扩展头扫描超过安全上限，不能使用不完整排除集继续改名。")
                }
                analysis.protected.formUnion(ObjCAutoRename.identifiers(in: data).intersection(analysis.candidates))
            }
        }
        let mapping = ObjCAutoRename.makeMap(analysis)
        let directory = inputs.workDirectory.appendingPathComponent("objc-rename-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let header = directory.appendingPathComponent("objc-map.h")
        let audit = directory.appendingPathComponent("objc-map.json")
        let payload: [String: Any] = [
            "version": 1, "sdkDigest": inputs.sdk.digest, "files": snapshots,
            "classes": mapping.classes, "protocols": mapping.protocols, "selectors": mapping.selectors,
            "excluded": analysis.candidates.intersection(analysis.protected).sorted(),
        ]
        try Data(mapping.header.utf8).write(to: header, options: .withoutOverwriting)
        try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]).write(to: audit, options: .withoutOverwriting)
        for path in [header.path, audit.path] { try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: path) }
        return StagedObjCRename(headerPath: header.path, auditPath: audit.path, mapping: mapping, snapshots: snapshots,
                               projectRoot: inputs.projectRoot, resourcePatterns: inputs.project.products.flatMap { $0.resources ?? [] })
    }

    /// 审计和编译之间不能沿用已变化的项目扫描结果；不重新随机生成另一张表掩盖变化。
    func verifyInputs(cancelled: () -> Bool) throws {
        let sources = Set(try Self.enumerate(projectRoot, extensions: Self.sourceExtensions, limit: 10000, cancelled: cancelled))
        var current = sources.union(try Self.enumerate(projectRoot, extensions: ["plist", "json", "xib", "storyboard", "nib"], limit: 10000, cancelled: cancelled))
        current.remove(ProjectStore.projectFileName)
        current.formUnion(try ProjectGlob.expand(resourcePatterns, in: projectRoot).map(\.relative))
        guard current.isSubset(of: Set(snapshots.keys)) else { throw BuildFailure("自动改名扫描后增加了源码或资源，请重新构建。") }
        for (path, digest) in snapshots {
            if cancelled() { throw BuildCancelled() }
            let data = try ProtectionFiles.read(path, in: projectRoot, maximumByteCount: 8 << 20)
            guard CanonicalJSON.sha256Tag(data) == digest else { throw BuildFailure("自动改名扫描后文件发生变化：\(path)，请重新构建。") }
        }
    }

    private static let headerExtensions: Set<String> = ["h", "hh", "hpp", "hxx", "inc", "def", "inl", "ipp"]
    private static let sourceExtensions: Set<String> = headerExtensions.union(["m", "mm", "c", "cpp", "cc", "cxx", "swift", "modulemap"])

    private static func enumerate(_ root: URL, extensions: Set<String>, limit: Int,
                                  allowSDKAliases: Bool = false, scanExtensionless: Bool = false, cancelled: () -> Bool) throws -> [String] {
        guard let real = CanonicalPath.resolve(root.path) else { throw BuildFailure("自动改名扫描目录无法规范化。") }
        let status = EnumerationStatus()
        guard let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: real), includingPropertiesForKeys: nil,
                                                         options: [.skipsHiddenFiles], errorHandler: { _, _ in status.markFailed(); return false }) else {
            throw BuildFailure("自动改名无法枚举扫描目录。")
        }
        var out: [String] = []
        var visited = 0
        for case let url as URL in walker {
            if cancelled() { throw BuildCancelled() }
            visited += 1
            guard visited <= 200000 else { throw BuildFailure("自动改名目录枚举超过安全上限。") }
            let path = url.path
            guard path.hasPrefix(real + "/") else { throw BuildFailure("自动改名枚举越过扫描目录。") }
            let relative = String(path.dropFirst(real.count + 1))
            var info = stat()
            guard lstat(path, &info) == 0 else { throw BuildFailure("自动改名扫描项无法读取：\(relative)") }
            let kind = info.st_mode & S_IFMT
            if kind == S_IFDIR { continue }
            let wanted = extensions.contains(url.pathExtension.lowercased()) || (scanExtensionless && url.pathExtension.isEmpty)
            if kind == S_IFLNK {
                guard allowSDKAliases else { throw BuildFailure("自动改名扫描不接受链接：\(relative)") }
                guard let target = CanonicalPath.resolve(path) else {
                    if !wanted { continue }
                    throw BuildFailure("SDK 头别名无法解析：\(relative)")
                }
                var targetInfo = stat()
                guard lstat(target, &targetInfo) == 0 else { throw BuildFailure("SDK 别名目标无法读取：\(relative)") }
                let directoryAlias = targetInfo.st_mode & S_IFMT == S_IFDIR
                if !wanted && !directoryAlias { continue }
                guard CanonicalPath.isCanonical(target, inside: real), target != real else {
                    throw BuildFailure("SDK 头别名越过同一 SDK：\(relative)")
                }
                let canonicalRelative = String(target.dropFirst(real.count + 1))
                guard !canonicalRelative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else {
                    throw BuildFailure("SDK 头别名指向未扫描的隐藏目录：\(relative)")
                }
                // 同一 SDK 内的非隐藏目标目录会由根枚举访问；不递归跟随别名，避免环。
                if directoryAlias { continue }
                guard targetInfo.st_mode & S_IFMT == S_IFREG else { throw BuildFailure("SDK 头别名不是普通文件：\(relative)") }
                out.append(canonicalRelative)
                guard out.count <= limit else { throw BuildFailure("SDK 头别名数量超过安全上限。") }
                continue
            }
            guard wanted else { continue }
            guard kind == S_IFREG else { throw BuildFailure("自动改名输入不是普通文件：\(relative)") }
            out.append(relative)
            guard out.count <= limit else { throw BuildFailure("自动改名扫描文件数量超过安全上限。") }
        }
        guard !status.failed else { throw BuildFailure("自动改名目录读取不完整，已中止。") }
        return Array(Set(out)).sorted()
    }

    private final class EnumerationStatus: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var failed: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func markFailed() { lock.lock(); defer { lock.unlock() }; value = true }
    }

    private static func strings(_ value: Any) throws -> String {
        var result = ""
        func append(_ text: String) throws {
            guard text.utf8.count < (16 << 20) - result.utf8.count else { throw BuildFailure("自动改名元数据解码超过 16 MiB。") }
            result += text
            result += "\n"
        }
        func walk(_ node: Any, depth: Int) throws {
            guard depth <= 128 else { throw BuildFailure("自动改名元数据嵌套超过 128 层。") }
            if let text = node as? String { try append(text) }
            else if let object = node as? [String: Any] {
                for (key, value) in object { try append(key); try walk(value, depth: depth + 1) }
            } else if let values = node as? [Any] {
                for value in values { try walk(value, depth: depth + 1) }
            }
        }
        try walk(value, depth: 0)
        return result
    }
}
