import ApelinCore
import Foundation

struct PluginSourceListing: Sendable {
    let sources: [PluginCatalogSource]
    let warnings: [String]
}

enum PluginSettingKind: String, Codable, Sendable { case string, number, boolean, select }
struct PluginSettingOption: Codable, Sendable {
    let value: String
    let label: String
    let localizedLabels: [String: String]?
    var title: String { PluginCatalogService.localized(localizedLabels, fallback: label) }
}
struct PluginSettingDescriptor: Codable, Sendable {
    let key: String
    let type: PluginSettingKind
    let title: String
    let localizedTitles: [String: String]?
    let description: String?
    let localizedDescriptions: [String: String]?
    let defaultValue: JSONValue?
    let options: [PluginSettingOption]?
    enum CodingKeys: String, CodingKey {
        case key, type, title, localizedTitles, description, localizedDescriptions, options
        case defaultValue = "default"
    }
    var displayTitle: String { PluginCatalogService.localized(localizedTitles, fallback: title) }
    var summary: String { PluginCatalogService.localized(localizedDescriptions, fallback: description ?? "") }
    func accepts(_ value: JSONValue) -> Bool {
        switch (type, value) {
        case (.string, let .string(text)): return text.utf8.count <= 4096 && !text.contains("\0")
        case (.number, let .number(number)): return number.isFinite
        case (.boolean, .bool): return true
        case (.select, let .string(text)): return options?.contains(where: { $0.value == text }) == true
        default: return false
        }
    }
    static func read(_ record: InstalledPlugin) throws -> [Self] {
        guard let raw = record.native.manifest["settings"] else { return [] }
        let descriptors = try JSONDecoder().decode([Self].self, from: JSONSerialization.data(withJSONObject: raw))
        var seen = Set<String>()
        guard descriptors.count <= 64, descriptors.allSatisfy({ descriptor in
            !descriptor.key.isEmpty && descriptor.key.utf8.count <= 96 && !descriptor.key.contains("\0") &&
            descriptor.title.utf8.count <= 256 && descriptor.summary.utf8.count <= 4096 &&
            seen.insert(descriptor.key).inserted && (descriptor.defaultValue.map { descriptor.accepts($0) } ?? true) &&
            (descriptor.type != .select || (descriptor.options.map { !$0.isEmpty && $0.count <= 64 && Set($0.map(\.value)).count == $0.count } ?? false))
        }) else { throw PluginManagementDataFailure.invalidSettings }
        return descriptors
    }
}

enum PluginManagementDataFailure: LocalizedError {
    case invalidState, invalidSettings, invalidValue, sourceExists, sourceLimit, missingRecord
    var errorDescription: String? {
        switch self {
        case .invalidState: return "插件管理数据格式不受支持；原数据保持不变，请先检查文件。"
        case .invalidSettings: return "插件的配置描述格式无效，不提供猜测的设置项。"
        case .invalidValue: return "配置值与清单声明的类型或选项不符，未保存。"
        case .sourceExists: return "此源已经存在，没有重复添加。"
        case .sourceLimit: return "自定义插件源已达三十二个上限；未删除旧条目腾位置。"
        case .missingRecord: return "插件已变化或不存在，请返回详情重新读取。"
        }
    }
}

struct PluginManagedDocument: @unchecked Sendable {
    let store: APPluginManagementDataStore
    let native: APPluginManagementDocument
    let object: [String: JSONValue]
    static func read(root: URL) throws -> Self {
        let store = try APPluginManagementDataStore(dataRoot: root)
        let document = try store.readDocument()
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(document.json.utf8))
        guard case let .object(object) = value else { throw PluginManagementDataFailure.invalidState }
        if let schema = object["schemaVersion"], schema != .number(1) { throw PluginManagementDataFailure.invalidState }
        return Self(store: store, native: document, object: object)
    }
    func write(_ object: [String: JSONValue]) throws -> Self {
        var updated = object
        updated["schemaVersion"] = .number(1)
        let data = try JSONEncoder().encode(JSONValue.object(updated))
        let result = try store.writeJSON(String(decoding: data, as: UTF8.self), replacing: native)
        return Self(store: store, native: result, object: updated)
    }
    func dictionary(_ key: String) throws -> [String: JSONValue] {
        guard let value = object[key] else { return [:] }
        guard case let .object(result) = value else { throw PluginManagementDataFailure.invalidState }
        return result
    }
    func array(_ key: String) throws -> [JSONValue] {
        guard let value = object[key] else { return [] }
        guard case let .array(result) = value else { throw PluginManagementDataFailure.invalidState }
        return result
    }
}

struct PluginConfigurationSnapshot: @unchecked Sendable {
    let record: InstalledPlugin
    let descriptors: [PluginSettingDescriptor]
    /// 只交付清单声明且类型正确的值；不把未知历史字段当成新能力。
    let values: [String: JSONValue]
    fileprivate let document: PluginManagedDocument
    fileprivate let preservedValues: [String: JSONValue]
}

/// 源和配置不进入旧 Plugins 目录，不迁移、删除或重写原授权与插件私有数据。
enum PluginStoreService {
    private static let io = DispatchQueue(label: "com.xyzl.apelin.plugin-store-management", qos: .userInitiated)
    static func perform<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            io.async {
                do { continuation.resume(returning: try autoreleasepool(invoking: work)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
    static func sources(root: URL = DataFolder.app.root) async throws -> PluginSourceListing {
        try await perform { try sourceListing(PluginManagedDocument.read(root: root)) }
    }
    private static func sourceListing(_ document: PluginManagedDocument) throws -> PluginSourceListing {
        var sources = [PluginCatalogService.defaultSource], warnings: [String] = []
        var seen: Set<String> = [PluginCatalogService.defaultURL]
        let raw = try document.array("sources")
        guard raw.count <= 128 else { throw PluginManagementDataFailure.sourceLimit }
        for value in raw {
            guard let text = value["url"]?.stringValue, let name = value["name"]?.stringValue,
                  !name.isEmpty, name.utf8.count <= 256, (try? PluginCatalogService.URLForRequest(text)) != nil else {
                warnings.append("一个无法载入的源条目已原样保留，不影响其他源。")
                continue
            }
            if seen.insert(text).inserted {
                if sources.count < 33 { sources.append(PluginCatalogSource(name: name, url: text)) }
                else { warnings.append("超出三十二个自定义源预算的条目已保留，但本轮不请求它。") }
            }
        }
        return PluginSourceListing(sources: sources, warnings: warnings)
    }
    static func addSource(name: String, url: String, root: URL = DataFolder.app.root) async throws -> PluginSourceListing {
        _ = try PluginCatalogService.URLForRequest(url)
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.utf8.count <= 256 else { throw PluginManagementDataFailure.invalidValue }
        return try await perform {
            let document = try PluginManagedDocument.read(root: root)
            let listing = try sourceListing(document)
            guard !listing.sources.contains(where: { $0.url == url }) else { throw PluginManagementDataFailure.sourceExists }
            var raw = try document.array("sources")
            guard raw.count < 32 else { throw PluginManagementDataFailure.sourceLimit }
            raw.append(.object(["name": .string(label), "url": .string(url), "isDefault": .bool(false)]))
            var object = document.object; object["sources"] = .array(raw)
            return try sourceListing(document.write(object))
        }
    }
    static func removeSource(_ source: PluginCatalogSource, root: URL = DataFolder.app.root) async throws -> PluginSourceListing {
        guard !source.isDefault else { throw PluginManagementDataFailure.invalidValue }
        return try await perform {
            let document = try PluginManagedDocument.read(root: root)
            var object = document.object
            object["sources"] = .array(try document.array("sources").filter { $0["url"]?.stringValue != source.url })
            return try sourceListing(document.write(object))
        }
    }
    static func configuration(_ record: InstalledPlugin, root: URL) throws -> PluginConfigurationSnapshot {
        let document = try PluginManagedDocument.read(root: root)
        return try configuration(record, document: document)
    }
    private static func configuration(_ record: InstalledPlugin, document: PluginManagedDocument) throws -> PluginConfigurationSnapshot {
        let descriptors = try PluginSettingDescriptor.read(record)
        let all = try document.dictionary("configurations")
        var raw: [String: JSONValue] = [:]
        if let existing = all[record.identifier] {
            guard case let .object(plugin) = existing else { throw PluginManagementDataFailure.invalidState }
            if let entries = plugin["byDigest"] {
                guard case let .object(digests) = entries else { throw PluginManagementDataFailure.invalidState }
                if let current = digests[record.reviewDigest] {
                    guard case let .object(values) = current else { throw PluginManagementDataFailure.invalidState }
                    raw = values
                }
            }
        }
        var values: [String: JSONValue] = [:]
        for descriptor in descriptors {
            if let value = raw[descriptor.key], descriptor.accepts(value) { values[descriptor.key] = value }
            else if let value = descriptor.defaultValue { values[descriptor.key] = value }
        }
        return PluginConfigurationSnapshot(record: record, descriptors: descriptors, values: values, document: document, preservedValues: raw)
    }
    static func saveConfiguration(_ snapshot: PluginConfigurationSnapshot, key: String, value: JSONValue) throws -> PluginConfigurationSnapshot {
        guard let descriptor = snapshot.descriptors.first(where: { $0.key == key }), descriptor.accepts(value) else { throw PluginManagementDataFailure.invalidValue }
        var object = snapshot.document.object
        var all = try snapshot.document.dictionary("configurations")
        var values = snapshot.preservedValues
        values[key] = value
        var plugin: [String: JSONValue] = [:]
        if let existing = all[snapshot.record.identifier] {
            guard case let .object(existingPlugin) = existing else { throw PluginManagementDataFailure.invalidState }
            plugin = existingPlugin
        }
        var digests: [String: JSONValue] = [:]
        if let old = plugin["byDigest"] {
            guard case let .object(existingDigests) = old else { throw PluginManagementDataFailure.invalidState }
            digests = existingDigests
        }
        digests[snapshot.record.reviewDigest] = .object(values)
        plugin["byDigest"] = .object(digests)
        all[snapshot.record.identifier] = .object(plugin)
        object["configurations"] = .object(all)
        return try configuration(snapshot.record, document: snapshot.document.write(object))
    }
    static func rememberSource(_ item: PluginCatalogItem, record: InstalledPlugin, root: URL) throws {
        let document = try PluginManagedDocument.read(root: root)
        var all = try document.dictionary("origins")
        all[record.identifier] = .object(["sourceURL": .string(item.source.url), "downloadURL": .string(item.entry.downloadURL),
            "digest": .string(record.reviewDigest), "version": .string(record.version), "sha256": item.entry.sha256.map(JSONValue.string) ?? .null])
        var object = document.object; object["origins"] = .object(all)
        _ = try document.write(object)
    }
    static func sourceURL(for record: InstalledPlugin, root: URL = DataFolder.app.root) async throws -> String? {
        try await perform {
            let document = try PluginManagedDocument.read(root: root)
            let origin = try document.dictionary("origins")[record.identifier]
            guard origin?["digest"]?.stringValue == record.reviewDigest else { return nil }
            return origin?["sourceURL"]?.stringValue
        }
    }
}

struct PluginRuntimeLogEntry: Sendable {
    let timestamp: Date
    let level: String
    let pluginID: String
    let message: String
}

/// 仅保存真实运行时送来的有界文本，既不回放日志也不从日志恢复任何操作。
actor PluginRuntimeLogStore {
    static let shared = PluginRuntimeLogStore()
    private var entries: [PluginRuntimeLogEntry] = []
    func append(pluginID: String, level: String, message: String) {
        guard PluginCatalogService.validID(pluginID) else { return }
        let safeLevel = ["debug", "info", "warn", "error"].contains(level) ? level : "info"
        let bounded = String(message.prefix(4096))
        let safe = bounded.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t" }
        let text = String(String.UnicodeScalarView(safe)).prefix(4096)
        entries.append(PluginRuntimeLogEntry(timestamp: Date(), level: safeLevel, pluginID: pluginID, message: String(text)))
        if entries.count > 500 { entries.removeFirst(entries.count - 500) }
    }
    func recent(pluginID: String?, limit: Int = 200) -> [PluginRuntimeLogEntry] {
        Array(entries.filter { pluginID == nil || $0.pluginID == pluginID }.suffix(max(0, min(500, limit))))
    }
}
