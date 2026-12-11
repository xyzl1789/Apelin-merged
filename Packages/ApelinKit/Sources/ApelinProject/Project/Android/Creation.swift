// Copyright (c) 2026 OwnGoal Studio and the Luros contributors
// SPDX-License-Identifier: MIT
import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

public extension ProjectStore {
    /// 与原生项目相同：同级私有暂存、写清单、初始化仓库，再用排他重命名交付。
    /// 创建只生成源码；工具链是否齐全由安卓构建检查报告。
    func createAndroid(
        name: String,
        template: AndroidTemplateID,
        applicationId: String,
        compileSdk: Int = 35,
        minSdk: Int = 24,
        targetSdk: Int? = nil,
        buildToolsVersion: String? = nil,
        gradleVersion: String? = nil,
        ndkVersion: String? = nil,
        cmakeVersion: String? = nil,
        automaticallyName: Bool = false,
    ) throws -> ProjectCreateResponse {
        if let problem = ProjectName.validate(name) { throw ApelinError(.badRequest, problem.reason) }
        let config = AndroidProjectConfig(
            templateID: template.rawValue,
            applicationId: applicationId,
            compileSdk: compileSdk,
            minSdk: minSdk,
            targetSdk: targetSdk ?? compileSdk,
            ndkEnabled: template.requiresNDK,
            buildToolsVersion: buildToolsVersion,
            gradleVersion: gradleVersion,
            ndkVersion: template.requiresNDK ? ndkVersion : nil,
            cmakeVersion: template.requiresNDK ? cmakeVersion : nil,
        )
        try config.validate()
        guard template.requiresNDK || (ndkVersion == nil && cmakeVersion == nil) else {
            throw ApelinError(.badRequest, "当前模板不使用 NDK，不能指定 NDK 或 CMake 版本。")
        }
        try dataFolder.makeLevels(to: projectsDirectory)
        let destination = projectsDirectory.appendingPathComponent(name, isDirectory: true)
        let staging = projectsDirectory.appendingPathComponent(".creating-" + UUID().uuidString, isDirectory: true)
        guard mkdir(staging.path, 0o700) == 0 else { throw ApelinError(.internal, "无法创建安卓项目暂存目录。") }
        defer { try? FileManager.default.removeItem(at: staging) }
        let id = UUID().uuidString.lowercased()
        let manifest = AndroidProjectManifest(projectID: id, displayName: name, autoName: automaticallyName, android: config)
        let data = try JSONEncoder().encode(manifest)
        let document = try StrictJSON.parse(data)
        try ProjectManifestFormat.data(document).write(to: staging.appendingPathComponent(Self.projectFileName), options: .withoutOverwriting)
        try AndroidProject.writeTemplate(template, name: name, applicationId: applicationId, config: config, into: staging)
        try EmptyRepository.make(in: staging)
        // .gitignore 是模板的一部分；不替换导入仓库自己的忽略规则。
        guard renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST || errno == ENOTEMPTY {
                throw ApelinError(.conflict, "已存在同名项目，请选择其他名称。")
            }
            throw ApelinError(.internal, "无法将安卓项目移入项目目录。")
        }
        return ProjectCreateResponse(projectID: id, name: name, path: destination.path)
    }

    /// 参数在协议边界逐项验证；不把错类型、未知键或非整数悄悄换成默认值。
    func createAndroid(_ request: ProjectCreateRequest, template: AndroidTemplateID) throws -> ProjectCreateResponse {
        guard request.outputFormat == nil else {
            throw ApelinError(.badRequest, "安卓模板生成 APK，不能指定 Debian 或 IPA 输出格式。")
        }
        let allowed: Set<String> = [
            "applicationId", "compileSdk", "minSdk", "targetSdk", "buildToolsVersion", "gradleVersion", "ndkVersion", "cmakeVersion",
        ]
        for key in request.values.keys.sorted() where !allowed.contains(key) {
            throw ApelinError(.badRequest, "未知的安卓模板参数：\(key)")
        }
        func string(_ key: String) throws -> String? {
            guard let value = request.values[key] else { return nil }
            guard case let .string(text) = value, !text.isEmpty else {
                throw ApelinError(.badRequest, "安卓模板参数 \(key) 必须是非空字符串。")
            }
            return text
        }
        func integer(_ key: String, fallback: Int) throws -> Int {
            guard let value = request.values[key] else { return fallback }
            switch value {
            case let .number(number):
                if let integer = Int(exactly: number) { return integer }
            case let .string(text):
                if let integer = Int(text) { return integer }
            default: break
            }
            throw ApelinError(.badRequest, "安卓模板参数 \(key) 必须是整数。")
        }
        let slug = request.name.lowercased().unicodeScalars.filter { (97 ... 122).contains($0.value) || (48 ... 57).contains($0.value) }
        let suffix = String(String.UnicodeScalarView(slug))
        let compileSdk = try integer("compileSdk", fallback: 35)
        return try createAndroid(
            name: request.name,
            template: template,
            applicationId: string("applicationId") ?? "com.xyzl.app\(suffix)",
            compileSdk: compileSdk,
            minSdk: integer("minSdk", fallback: 24),
            targetSdk: integer("targetSdk", fallback: compileSdk),
            buildToolsVersion: string("buildToolsVersion"),
            gradleVersion: string("gradleVersion"),
            ndkVersion: string("ndkVersion"),
            cmakeVersion: string("cmakeVersion"),
            automaticallyName: request.automaticallyName == true,
        )
    }
}
