import ApelinCore
import ApelinProtocol
import Foundation

public extension ProjectMetadata {
    /// 仅应用手工界面调用；工作进程不获得修改其他项目配置的捷径。
    /// 候选配置和摘要先全部算完，再由带版本检查的文件对象原子替换。
    static func obfuscation(
        _ request: ProjectConfigureObfuscationRequest,
        in folder: DataFolder,
    ) throws -> ProjectConfigureObfuscationResponse {
        let allowed: Set<String> = ["deadStrip", "hideInlines", "swiftReflection", "stripAll", "autoObjCRename", "stringEncryption", "bogusControlFlow", "instructionSubstitution", "cxxObfusheader"]
        guard !request.members.isEmpty, request.members.keys.allSatisfy(allowed.contains) else {
            throw ApelinError(.badRequest, "请选择受支持的代码保护选项。")
        }
        ProjectManifestFile.lock.lock()
        defer { ProjectManifestFile.lock.unlock() }
        let located = try? ProjectStore(dataFolder: folder).root(of: request.projectID)
        guard let candidate = located?.root ?? folder.project(named: request.projectID),
              let projects = CanonicalPath.resolve(folder.projects.path),
              let root = CanonicalPath.resolve(candidate.path),
              CanonicalPath.isCanonical(root, inside: projects),
              CanonicalPath.components(root).count == CanonicalPath.components(projects).count + 1
        else {
            throw ApelinError(.notFound, "项目文件夹已不可用。")
        }
        let file = try ProjectManifestFile(root: root)
        let loaded = try ProjectValidation.load(file.original)
        let project = loaded.project
        let configurationName: ConfigurationName = request.configuration == .debug ? .debug : .release
        guard case var .object(document) = loaded.document,
              var configurations = document["configurations"]?.objectValue,
              var configuration = configurations[configurationName.rawValue]?.objectValue
        else {
            throw ApelinError(.badRequest, "项目没有所选的构建配置。")
        }
        let rootURL = URL(fileURLWithPath: root)
        var usesSwift = !(project.swiftModules ?? []).isEmpty
        var usesObjC = false
        var usesCXX = (project.swiftModules ?? []).contains { $0.cxxInterop == true }
        for product in project.products {
            if try project.cxxInteropSettings(for: product).enabled { usesCXX = true }
            for match in try ProjectGlob.expand(product.sources, in: rootURL) {
                guard let language = SourceLanguage(path: match.relative) else { continue }
                usesSwift = usesSwift || language == .swift
                usesObjC = usesObjC || language.isObjC
                usesCXX = usesCXX || language.isCXX
            }
        }
        var options = configuration["obfuscation"]?.objectValue ?? JSONObject()
        for (member, enabled) in request.members.sorted(by: { $0.key < $1.key }) {
            if enabled && member == "autoObjCRename" && (!usesObjC || usesSwift) {
                throw ApelinError(.badRequest, "自动改名需要 Objective-C 或 Objective-C++ 源码，且暂不支持 Swift 混编或 Swift 模块。")
            }
            if enabled && member == "hideInlines" && !usesCXX {
                throw ApelinError(.badRequest, "项目未编译 C++、Objective-C++，也未启用 C++ 互操作，不能隐藏内联符号。")
            }
            if enabled && member == "cxxObfusheader" && !usesCXX {
                throw ApelinError(.badRequest, "项目未编译 C++、Objective-C++，也未启用 C++ 互操作，不能启用 obfusheader。")
            }
            if enabled && member == "cxxObfusheader",
               project.products.contains(where: { $0.cxxStandard == "c++11" || $0.cxxStandard == "gnu++11" })
            {
                throw ApelinError(.badRequest, "obfusheader 需要 C++14 或更高标准，请先调整产品的 C++ 标准。")
            }
            if enabled && member == "swiftReflection" && !usesSwift {
                throw ApelinError(.badRequest, "项目没有 Swift 源码，不能关闭 Swift 反射元数据。")
            }
            if enabled {
                options[member] = member == "swiftReflection" ? .string("none") : .bool(true)
            } else {
                options[member] = nil
            }
        }
        configuration["obfuscation"] = options.isEmpty ? nil : .object(options)
        configurations[configurationName.rawValue] = .object(configuration)
        document["configurations"] = .object(configurations)
        let candidateDocument = JSONDocument.object(document)
        let bytes = ProjectManifestFormat.data(candidateDocument)
        let updated = try ProjectValidation.load(bytes).project
        let digests = try ApprovalDigests.compute(candidateDocument, root: rootURL)
        guard try file.replace(with: bytes, ownerRequired: false) else {
            throw ApelinError(.conflict, "修改代码保护时项目已变化，请重新读取后再试。")
        }
        return ProjectConfigureObfuscationResponse(
            projectID: project.projectID,
            configuration: request.configuration,
            enabled: updated.configuration(configurationName).obfuscation?.isActive == true,
            descriptionDigests: DescriptionDigests(build: digests.build.digest, packaging: digests.packaging.digest),
        )
    }
}
