// Copyright (c) 2026 OwnGoal Studio and the Luros contributors
// SPDX-License-Identifier: MIT
import ApelinCore
import ApelinProtocol
import Foundation

public extension AndroidProjectConfig {
    /// 在任何路径拼接、源码替换和 Gradle 调用之前拒绝不合法配置。
    func validate() throws {
        func require(_ condition: Bool, _ field: String, _ message: String) throws {
            guard condition else { throw ApelinError(.badRequest, "/android/\(field)：\(message)") }
        }
        let keywordComponents: Set<String> = [
            "abstract", "assert", "boolean", "break", "byte", "case", "catch", "char", "class", "const",
            "continue", "default", "do", "double", "else", "enum", "extends", "false", "final", "finally",
            "float", "for", "goto", "if", "implements", "import", "instanceof", "int", "interface", "long",
            "native", "new", "null", "package", "private", "protected", "public", "return", "short", "static",
            "strictfp", "super", "switch", "synchronized", "this", "throw", "throws", "transient", "true",
            "try", "void", "volatile", "while", "as", "as?", "fun", "in", "is", "object", "typealias", "typeof",
            "val", "var", "when",
        ]
        let parts = applicationId.split(separator: ".", omittingEmptySubsequences: false)
        try require(applicationId.utf8.count <= 255 && parts.count >= 2
            && parts.allSatisfy { Self.matches(#"^[A-Za-z][A-Za-z0-9_]*$"#, String($0)) && !keywordComponents.contains(String($0)) },
            "applicationId", "请使用至少两段、以英文字母开头的应用标识，例如 com.example.myapp。")
        try require(Self.matches(#"^[A-Za-z_][A-Za-z0-9_-]*(/[A-Za-z_][A-Za-z0-9_-]*)*$"#, module),
                    "module", "模块必须是项目内的相对目录，不能包含空段、点段或路径转义。")
        try require((1 ... 10000).contains(compileSdk), "compileSdk", "API 级别必须在 1 到 10000 之间。")
        try require((1 ... compileSdk).contains(targetSdk), "targetSdk", "目标 API 不能超过编译 API。")
        try require((1 ... targetSdk).contains(minSdk), "minSdk", "最低 API 不能超过目标 API。")
        for (field, value) in [
            ("buildToolsVersion", buildToolsVersion), ("gradleVersion", gradleVersion),
            ("ndkVersion", ndkVersion), ("cmakeVersion", cmakeVersion),
        ] {
            if let value {
                try require(value.utf8.count <= 80 && Self.matches(#"^[0-9]+(\.[0-9]+)*([-+][A-Za-z0-9._-]+)?$"#, value),
                            field, "版本必须是合法版本号，不能包含路径、引号或控制字符。")
            }
        }
        if let maxHeapMB {
            try require((128 ... 65536).contains(maxHeapMB), "maxHeapMB", "堆内存上限必须在 128 到 65536 MB 之间。")
        }
        if let keystoreID {
            try require(keystoreID.utf8.count <= 128 && Self.matches(#"^[A-Za-z0-9_-]+$"#, keystoreID),
                        "keystoreID", "密钥库标识只能包含英文字母、数字、下划线和连字符。")
        }
        if let extraGradleArgs {
            try require(extraGradleArgs.count <= 64 && extraGradleArgs.allSatisfy {
                !$0.isEmpty && $0.utf8.count <= 4096 && !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
            }, "extraGradleArgs", "Gradle 参数过多、过长、为空或包含控制字符。")
        }
    }

    private static func matches(_ pattern: String, _ value: String) -> Bool {
        guard let range = value.range(of: pattern, options: .regularExpression) else { return false }
        return range == value.startIndex ..< value.endIndex
    }
}

public extension AndroidProject {
    /// 显式清单必须完整且类型正确；失败不能悄悄当作导入仓库重新猜测参数。
    static func loadManifest(in root: URL) throws -> AndroidProjectManifest? {
        let path = root.appendingPathComponent(ProjectStore.projectFileName)
        var info = stat()
        guard lstat(path.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw ApelinError(.badRequest, "无法读取安卓项目清单。")
        }
        let text = try readProjectText(ProjectStore.projectFileName, in: root, maximumByteCount: 1 << 20)
        let data = Data(text.utf8)
        let document: JSONDocument
        do {
            document = try StrictJSON.parse(data)
        } catch {
            return nil
        }
        guard isAndroidManifest(document) else { return nil }
        let manifest: AndroidProjectManifest
        do {
            manifest = try JSONDecoder().decode(AndroidProjectManifest.self, from: data)
        } catch {
            throw ApelinError(.badRequest, "安卓项目清单缺少必需字段或字段类型错误：\(error)")
        }
        guard manifest.schemaVersion == ProjectStore.projectSchemaVersion,
              !manifest.projectID.isEmpty,
              manifest.kind == kindName, manifest.buildSystem == buildSystemName
        else { throw ApelinError(.badRequest, "安卓项目清单的版本、身份或构建系统不正确。") }
        try manifest.android.validate()
        return manifest
    }

    /// 与 `ProjectFiles` 使用相同的规范化边界，再对读取长度设上限。
    static func readProjectText(_ relative: String, in root: URL, maximumByteCount: Int) throws -> String {
        let path = try ProjectFiles.resolve(relative, in: root)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let handle = FileHandle(forReadingAtPath: path)
        else { throw ApelinError(.badRequest, "\(relative) 不是项目内可读的普通文件。") }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumByteCount + 1) ?? Data()
        guard data.count <= maximumByteCount else { throw ApelinError(.badRequest, "\(relative) 超过允许的文件大小。") }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ApelinError(.badRequest, "\(relative) 不是 UTF-8 文本。")
        }
        return text
    }
}
