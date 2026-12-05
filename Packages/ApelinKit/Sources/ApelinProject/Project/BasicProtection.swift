/// 基础保护选项的唯一编译参数来源；默认不添加任何参数。
/// 不运行外部插件，也不改写项目源码或 Objective-C 名称。
public enum BasicProtection {
    public static func cxxFlags(_ options: ProjectDocument.Obfuscation?) -> [String] {
        options?.hideInlines == true ? ["-fvisibility-inlines-hidden"] : []
    }

    public static func swiftFlags(_ options: ProjectDocument.Obfuscation?) -> [String] {
        guard let reflection = options?.swiftReflection else { return [] }
        switch reflection {
        case .withoutNames: return ["-Xfrontend", "-disable-reflection-names"]
        case .none: return ["-Xfrontend", "-disable-reflection-metadata"]
        case .full: return []
        }
    }

    public static func linkFlags(_ options: ProjectDocument.Obfuscation?, usesSwift: Bool) -> [String] {
        guard options?.deadStrip == true else { return [] }
        return usesSwift ? ["-Xlinker", "-dead_strip"] : ["-Wl,-dead_strip"]
    }

    public static func stripFlags(
        _ options: ProjectDocument.Obfuscation?,
        productType: ProductType,
        style: ProjectDocument.StripStyle,
    ) -> [String] {
        if style == .debug { return ["-S"] }
        if options?.stripAll == true && (productType == .app || productType == .executable) { return [] }
        return ["-x"]
    }

    /// IR 变换每次选点不同，整次构建都不读写编译缓存，含被引用模块。
    public static func rewritesIR(_ options: ProjectDocument.Obfuscation?) -> Bool {
        options?.bogusControlFlow == true || options?.instructionSubstitution == true
            || options?.stringEncryption == true
    }

    public static func irRecompileFlags(_ options: ProjectDocument.Obfuscation?) -> [String] {
        rewritesIR(options) ? ["-Xclang", "-disable-llvm-passes"] : []
    }

    public static func randomizesBuild(_ options: ProjectDocument.Obfuscation?) -> Bool {
        rewritesIR(options) || options?.autoObjCRename == true
    }

    /// 原始导入／预处理标志可以绕过项目、SDK 和扩展头的扫描范围，自动改名不能猜测它们。
    public static func hasUnscannedRenameFlags(_ project: ProjectDocument, configuration: ProjectDocument.Configuration) -> Bool {
        var flags = (configuration.cFlags ?? []) + (configuration.cxxFlags ?? [])
        for step in project.build.steps {
            if case let .compile(_, extra) = step { flags += extra }
        }
        let prefixes = ["-I", "-F", "-i", "-Xclang", "-D", "-U", "--sysroot", "-resource-dir", "-fmodule", "-fcxx-modules", "-trigraphs", "-Wp,"]
        return flags.contains { flag in prefixes.contains(where: flag.hasPrefix) }
    }

    /// 每个编译单元都包含此值，包含被引用的 Swift 模块，避免换配置后复用旧对象。
    public static func cacheValue(_ options: ProjectDocument.Obfuscation?) -> JSONDocument {
        .object(JSONObject([
            ("deadStrip", .bool(options?.deadStrip == true)),
            ("hideInlines", .bool(options?.hideInlines == true)),
            ("swiftReflection", .string(options?.swiftReflection?.rawValue ?? "full")),
            ("stripAll", .bool(options?.stripAll == true)),
            ("cxxObfusheader", .bool(options?.cxxObfusheader == true)),
            ("stringEncryption", .bool(options?.stringEncryption == true)),
            ("bogusControlFlow", .bool(options?.bogusControlFlow == true)),
            ("instructionSubstitution", .bool(options?.instructionSubstitution == true)),
            ("autoObjCRename", .bool(options?.autoObjCRename == true)),
            ("objcExclude", .array((options?.objcExclude ?? []).sorted().map { .string($0) })),
        ]))
    }
}
