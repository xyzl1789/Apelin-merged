import ApelinCore
import ApelinProtocol
import Foundation

/// Gradle Android 项目的构建参数。与 iOS 的 `ProjectDocument` 分开，避免把安卓工程伪装成 iOS 产品。
public struct AndroidProjectConfig: Codable, Sendable, Equatable {
    public var templateID: String?
    public var applicationId: String
    public var module: String
    public var compileSdk: Int
    public var minSdk: Int
    public var targetSdk: Int
    public var ndkEnabled: Bool
    public var buildToolsVersion: String?
    public var gradleVersion: String?
    public var ndkVersion: String?
    public var cmakeVersion: String?
    public var maxHeapMB: Int?
    public var keystoreID: String?
    public var extraGradleArgs: [String]?

    public init(
        templateID: String? = nil,
        applicationId: String,
        module: String = "app",
        compileSdk: Int = 35,
        minSdk: Int = 24,
        targetSdk: Int = 35,
        ndkEnabled: Bool = false,
        buildToolsVersion: String? = nil,
        gradleVersion: String? = nil,
        ndkVersion: String? = nil,
        cmakeVersion: String? = nil,
        maxHeapMB: Int? = nil,
        keystoreID: String? = nil,
        extraGradleArgs: [String]? = nil
    ) {
        self.templateID = templateID
        self.applicationId = applicationId
        self.module = module
        self.compileSdk = compileSdk
        self.minSdk = minSdk
        self.targetSdk = targetSdk
        self.ndkEnabled = ndkEnabled
        self.buildToolsVersion = buildToolsVersion
        self.gradleVersion = gradleVersion
        self.ndkVersion = ndkVersion
        self.cmakeVersion = cmakeVersion
        self.maxHeapMB = maxHeapMB
        self.keystoreID = keystoreID
        self.extraGradleArgs = extraGradleArgs
    }

    private enum CodingKeys: String, CodingKey {
        case templateID, applicationId, module, compileSdk, minSdk, targetSdk, ndkEnabled
        case buildToolsVersion, gradleVersion, ndkVersion, cmakeVersion, maxHeapMB, keystoreID, extraGradleArgs
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        templateID = try values.decodeIfPresent(String.self, forKey: .templateID)
        applicationId = try values.decode(String.self, forKey: .applicationId)
        module = try values.decodeIfPresent(String.self, forKey: .module) ?? "app"
        compileSdk = try values.decodeIfPresent(Int.self, forKey: .compileSdk) ?? 35
        minSdk = try values.decodeIfPresent(Int.self, forKey: .minSdk) ?? 24
        targetSdk = try values.decodeIfPresent(Int.self, forKey: .targetSdk) ?? compileSdk
        ndkEnabled = try values.decodeIfPresent(Bool.self, forKey: .ndkEnabled) ?? false
        buildToolsVersion = try values.decodeIfPresent(String.self, forKey: .buildToolsVersion)
        gradleVersion = try values.decodeIfPresent(String.self, forKey: .gradleVersion)
        ndkVersion = try values.decodeIfPresent(String.self, forKey: .ndkVersion)
        cmakeVersion = try values.decodeIfPresent(String.self, forKey: .cmakeVersion)
        maxHeapMB = try values.decodeIfPresent(Int.self, forKey: .maxHeapMB)
        keystoreID = try values.decodeIfPresent(String.self, forKey: .keystoreID)
        extraGradleArgs = try values.decodeIfPresent([String].self, forKey: .extraGradleArgs)
    }
}

/// 安卓项目根目录中的 `apelin-project.json`。
public struct AndroidProjectManifest: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var projectID: String
    public var kind: String
    public var buildSystem: String
    public var displayName: String?
    public var autoName: Bool?
    public var android: AndroidProjectConfig

    public init(
        schemaVersion: Int = ProjectStore.projectSchemaVersion,
        projectID: String,
        kind: String = AndroidProject.kindName,
        buildSystem: String = AndroidProject.buildSystemName,
        displayName: String? = nil,
        autoName: Bool? = nil,
        android: AndroidProjectConfig
    ) {
        self.schemaVersion = schemaVersion
        self.projectID = projectID
        self.kind = kind
        self.buildSystem = buildSystem
        self.displayName = displayName
        self.autoName = autoName
        self.android = android
    }
}

/// 已解析的安卓工程；`autoDetected` 表示参数来自 Gradle 文件探测。
public struct ResolvedAndroidProject: Sendable, Equatable {
    public var projectID: String
    public var name: String
    public var root: URL
    public var config: AndroidProjectConfig
    public var autoDetected: Bool

    public init(projectID: String, name: String, root: URL, config: AndroidProjectConfig, autoDetected: Bool) {
        self.projectID = projectID
        self.name = name
        self.root = root
        self.config = config
        self.autoDetected = autoDetected
    }
}

/// 识别标准 Gradle Android 应用，并读取显式安卓清单或常见 Gradle 配置。
public enum AndroidProject {
    public static let kindName = "android"
    public static let buildSystemName = "gradle"

    public static func isAndroidManifest(_ manifest: JSONDocument) -> Bool {
        manifest["kind"]?.stringValue == kindName || manifest["buildSystem"]?.stringValue == buildSystemName
    }

    public static func isGradleAndroidProject(root: URL, manifest: JSONDocument? = nil) -> Bool {
        if let manifest, isAndroidManifest(manifest) { return true }
        let hasSettings = ["settings.gradle.kts", "settings.gradle"].contains {
            readText($0, in: root, maximumByteCount: 1 << 20) != nil
        }
        guard hasSettings else { return false }
        let buildFiles = ["app/build.gradle.kts", "app/build.gradle"]
        return buildFiles.contains { path in
            guard let text = readText(path, in: root, maximumByteCount: 2 << 20) else { return false }
            return text.contains("com.android.application") || text.contains("android {")
        }
    }

    /// 从项目文件读取显式配置；导入的标准 Gradle 仓库则由其构建文件推断。
    public static func resolve(projectID: String, name: String, root: URL) -> ResolvedAndroidProject? {
        try? resolveChecked(projectID: projectID, name: name, root: root)
    }

    /// 构建与检查使用抛错入口；只读摘要可以使用上面的可选探测入口。
    public static func resolveChecked(projectID: String, name: String, root: URL) throws -> ResolvedAndroidProject? {
        if let manifest = try loadManifest(in: root) {
            guard manifest.projectID == projectID else {
                throw ApelinError(.badRequest, "安卓项目清单身份与当前项目不一致。")
            }
            return ResolvedAndroidProject(
                projectID: projectID, name: manifest.displayName ?? name, root: root,
                config: manifest.android, autoDetected: false
            )
        }
        // 不让仓库里附带的 Gradle 示例覆盖既有 iOS 项目或显式外部构建脚本。
        var workspaceKeystoreID: String?
        if let text = readText(ProjectStore.projectFileName, in: root, maximumByteCount: 1 << 20) {
            guard let manifest = try? StrictJSON.parse(Data(text.utf8)) else { return nil }
            if let kind = manifest["kind"]?.stringValue, kind != "workspace" { return nil }
            if manifest["external"]?["script"]?.stringValue != nil { return nil }
            if let binding = manifest["android"]?["keystoreID"] {
                guard manifest["projectID"]?.stringValue == projectID, let id = binding.stringValue,
                      AndroidSigningSecret.isValidID(id) else {
                    throw ApelinError(.badRequest, "安卓工作区的签名绑定无效。")
                }
                workspaceKeystoreID = id
            }
        }

        guard isGradleAndroidProject(root: root) else { return nil }
        let module = "app"
        let buildCandidates = ["app/build.gradle.kts", "app/build.gradle"]
        guard let text = buildCandidates.compactMap({ readText($0, in: root, maximumByteCount: 2 << 20) }).first else {
            return nil
        }
        let applicationId = extractQuotedValue(keys: ["applicationId", "namespace"], in: text)
            ?? "com.example.\(sanitizedIdentifierComponent(name))"
        let compileSdk = extractIntValue(keys: ["compileSdk", "compileSdkVersion"], in: text) ?? 35
        let minSdk = extractIntValue(keys: ["minSdk", "minSdkVersion"], in: text) ?? 24
        let targetSdk = extractIntValue(keys: ["targetSdk", "targetSdkVersion"], in: text) ?? compileSdk
        let config = AndroidProjectConfig(
            applicationId: applicationId,
            module: module,
            compileSdk: compileSdk,
            minSdk: minSdk,
            targetSdk: targetSdk,
            ndkEnabled: text.contains("externalNativeBuild"),
            buildToolsVersion: extractQuotedValue(keys: ["buildToolsVersion"], in: text),
            gradleVersion: extractWrapperGradleVersion(in: root),
            ndkVersion: extractQuotedValue(keys: ["ndkVersion"], in: text),
            cmakeVersion: extractCMakeVersion(in: text),
            keystoreID: workspaceKeystoreID
        )
        try config.validate()
        return ResolvedAndroidProject(projectID: projectID, name: name, root: root, config: config, autoDetected: true)
    }

    private static func readText(_ relative: String, in root: URL, maximumByteCount: Int) -> String? {
        try? readProjectText(relative, in: root, maximumByteCount: maximumByteCount)
    }

    private static func sanitizedIdentifierComponent(_ raw: String) -> String {
        let allowed = raw.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        let value = String(String.UnicodeScalarView(allowed))
        guard let first = value.first, first.isLetter else { return "app" + value }
        return value
    }

    private static func extractQuotedValue(keys: [String], in text: String) -> String? {
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            for key in keys where trimmed.hasPrefix(key) {
                for quote: Character in ["\"", "'"] {
                    guard let start = trimmed.firstIndex(of: quote),
                          let end = trimmed[trimmed.index(after: start)...].firstIndex(of: quote),
                          start < end
                    else { continue }
                    let value = String(trimmed[trimmed.index(after: start)..<end])
                    if !value.isEmpty { return value }
                }
            }
        }
        return nil
    }

    private static func extractIntValue(keys: [String], in text: String) -> Int? {
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            for key in keys where trimmed.hasPrefix(key) {
                let tail = trimmed.dropFirst(key.count)
                guard let first = tail.first, first == " " || first == "=" || first == "(" else { continue }
                let digits = tail.drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber })
                if let value = Int(digits), value > 0 { return value }
            }
        }
        return nil
    }

    private static func extractCMakeVersion(in text: String) -> String? {
        let pattern = #"cmake\s*\{[\s\S]{0,500}?version\s*=\s*[\"']([^\"']+)[\"']"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    private static func extractWrapperGradleVersion(in root: URL) -> String? {
        guard let text = readText("gradle/wrapper/gradle-wrapper.properties", in: root, maximumByteCount: 1 << 20),
              let range = text.range(of: "gradle-") else { return nil }
        let version = text[range.upperBound...].prefix { $0.isNumber || $0 == "." }
        return version.isEmpty ? nil : String(version)
    }
}
