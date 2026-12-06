import CoreFoundation
import Foundation

/// 语义来自 Luros v1.0.8（93341227）的 Operations/Plugins.swift；这里只接受数据。
struct PluginCatalogSource: Sendable, Equatable, Identifiable {
    let name: String
    let url: String
    var id: String { url }
    var isDefault: Bool { url == PluginCatalogService.defaultURL }
}

struct PluginCatalogEntry: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let localizedNames: [String: String]?
    let version: String
    let author: String?
    let description: String?
    let localizedDescriptions: [String: String]?
    let icon: String?
    let downloadURL: String
    let sha256: String?
    let homepage: String?
    let tags: [String]?
    var displayName: String { PluginCatalogService.localized(localizedNames, fallback: name) }
    var summary: String { PluginCatalogService.localized(localizedDescriptions, fallback: description ?? "") }
}

struct PluginCatalogItem: Sendable, Equatable, Identifiable {
    let source: PluginCatalogSource
    let entry: PluginCatalogEntry
    // 同 ID 的不同源不能互相覆盖，也不能静默改用另一个源更新。
    var id: String { source.url + "\n" + entry.id }
}

struct PluginCatalogListing: Sendable {
    let items: [PluginCatalogItem]
    let warnings: [String]
}

enum PluginCatalogFailure: LocalizedError {
    case invalidURL, invalidIndex, invalidEntry, checksum, identity, tooLarge, http(Int), insecureRedirect
    var errorDescription: String? {
        switch self {
        case .invalidURL: return "源或下载地址须为无凭据、无查询和片段的 HTTPS 域名地址，不接受本地名称或 IP 字面量。"
        case .invalidIndex: return "商店索引格式不符或超过预算，未用空目录替换上次显示。"
        case .invalidEntry: return "商店条目的标识、版本、地址或 SHA-256 无效，未下载。"
        case .checksum: return "ZIP 的实际 SHA-256 与索引声明不符；未导入、授权或启动。"
        case .identity: return "ZIP 清单中的标识或版本与所选商店条目不符；未导入。"
        case .tooLarge: return "响应超过索引或 ZIP 固定字节预算，下载已取消。"
        case let .http(code): return "源返回 HTTP \(code)，请稍后重试。"
        case .insecureRedirect: return "源重定向到不允许的地址，未继续下载。"
        }
    }
}

/// 默认源逐字来自固定上游，不猜测 GitHub API，也不以本地导入冒充商店。
enum PluginCatalogService {
    static let defaultURL = "https://raw.githubusercontent.com/1103945342/LurosPlugins/main/index.json"
    static let defaultSource = PluginCatalogSource(name: "LurosPlugins 官方源", url: defaultURL)
    static let indexLimit = 1024 * 1024
    static let archiveLimit = 8 * 1024 * 1024 + 64 * 1024 + 256 * 1024 + 128 * 1024

    static func localized(_ map: [String: String]?, fallback: String) -> String {
        for key in ["zh-Hans", "zh-CN", "zh", "zh-Hans-CN"] {
            if let text = map?[key], !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
        }
        return fallback
    }
    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 96 && !id.hasPrefix(".") && !id.hasSuffix(".") && !id.contains("..") &&
        id.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0) }
    }
    static func URLForRequest(_ text: String) throws -> URL {
        guard text.utf8.count <= 2048, !text.contains("\0"),
              let parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port == nil || parts.port == 443, let host = parts.host?.lowercased(),
              host.contains("."), host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }),
              !host.hasSuffix("."), !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
              !host.hasSuffix(".internal"), !host.hasSuffix(".lan"),
              host.split(separator: ".").contains(where: { $0.contains(where: { $0.isLetter }) }),
              let url = parts.url else { throw PluginCatalogFailure.invalidURL }
        return url
    }
    static func parse(_ data: Data, source: PluginCatalogSource) throws -> PluginCatalogListing {
        guard data.count <= indexLimit,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = root["plugins"] as? [Any], raw.count <= 512 else { throw PluginCatalogFailure.invalidIndex }
        if let version = root["schemaVersion"] {
            guard let number = version as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue == 1 else { throw PluginCatalogFailure.invalidIndex }
        }
        var items: [PluginCatalogItem] = [], warnings: [String] = [], seen = Set<String>()
        for (index, value) in raw.enumerated() {
            do {
                let entry = try JSONDecoder().decode(PluginCatalogEntry.self, from: JSONSerialization.data(withJSONObject: value))
                guard validID(entry.id), !entry.name.isEmpty, entry.name.utf8.count <= 256,
                      !entry.version.isEmpty, entry.version.utf8.count <= 64,
                      (entry.description?.utf8.count ?? 0) <= 8192,
                      (entry.author?.utf8.count ?? 0) <= 256,
                      entry.localizedNames?.values.allSatisfy({ $0.utf8.count <= 256 }) ?? true,
                      entry.localizedDescriptions?.values.allSatisfy({ $0.utf8.count <= 8192 }) ?? true,
                      !seen.contains(entry.id) else { throw PluginCatalogFailure.invalidEntry }
                _ = try URLForRequest(entry.downloadURL)
                if let checksum = entry.sha256 {
                    guard checksum.utf8.count == 64, checksum.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }) else { throw PluginCatalogFailure.invalidEntry }
                }
                seen.insert(entry.id)
                items.append(PluginCatalogItem(source: source, entry: entry))
            } catch {
                warnings.append("\(source.name)：第 \(index + 1) 个索引条目无效或重名，已跳过；没有执行其文字。")
            }
        }
        return PluginCatalogListing(items: items, warnings: warnings)
    }
    static func fetch(_ sources: [PluginCatalogSource]) async throws -> PluginCatalogListing {
        var items: [PluginCatalogItem] = [], warnings: [String] = []
        for source in sources {
            try Task.checkCancellation()
            do {
                let data = try await download(try URLForRequest(source.url), limit: indexLimit)
                let listing = try parse(data, source: source)
                items += listing.items
                warnings += listing.warnings
            } catch is CancellationError { throw CancellationError() }
            catch { warnings.append("\(source.name)：\(error.localizedDescription)") }
        }
        return PluginCatalogListing(items: items, warnings: warnings)
    }
    static func prepare(_ item: PluginCatalogItem) async throws -> PreparedPluginImport {
        // 本次不可变 entry 与本次响应的同一份字节一直持有到审核完成，确认后不重新下载。
        let data = try await download(try URLForRequest(item.entry.downloadURL), limit: archiveLimit)
        return try await PluginManagementService.prepareDownload(data, item: item)
    }
    private static func download(_ url: URL, limit: Int) async throws -> Data {
        let delegate = PluginCatalogRedirectPolicy()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 45
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Luros-PluginStore/1.0", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw PluginCatalogFailure.invalidIndex }
        guard (200...299).contains(http.statusCode) else { throw PluginCatalogFailure.http(http.statusCode) }
        guard let final = http.url, (try? URLForRequest(final.absoluteString)) != nil else { throw PluginCatalogFailure.insecureRedirect }
        guard response.expectedContentLength <= Int64(limit) else { throw PluginCatalogFailure.tooLarge }
        var result = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard result.count < limit else { throw PluginCatalogFailure.tooLarge }
            result.append(byte)
        }
        return result
    }
}

private final class PluginCatalogRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    @objc dynamic func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, (try? PluginCatalogService.URLForRequest(url.absoluteString)) != nil else { completionHandler(nil); return }
        completionHandler(request)
    }
}
