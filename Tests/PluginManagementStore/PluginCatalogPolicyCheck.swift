import Foundation

// 只隔离此文件不用的安装接点；被测试的URL与索引解析均直接调用生产实现。
struct PreparedPluginImport: Sendable {}
enum PluginManagementService {
    static func prepareDownload(_: Data, item _: PluginCatalogItem) async throws -> PreparedPluginImport { throw CheckFailure.unexpected }
}
enum CheckFailure: Error { case unexpected, assertion(String) }

@main
struct PluginCatalogPolicyCheck {
    static func check(_ condition: @autoclosure () throws -> Bool, _ label: String) throws {
        guard try condition() else { throw CheckFailure.assertion(label) }
    }
    static func rejects(_ action: () throws -> Void, _ label: String) throws {
        do { try action() } catch is PluginCatalogFailure { return }
        throw CheckFailure.assertion(label)
    }
    static func entry(_ id: String = "community.example", url: String = "https://raw.githubusercontent.com/owner/repo/main/plugin.zip", checksum: String? = nil) -> [String: Any] {
        var value: [String: Any] = ["id": id, "name": "Example", "version": "1.0.0", "downloadURL": url,
            "localizedNames": ["zh-Hans": "中文插件"], "localizedDescriptions": ["zh-Hans": "日志文字不是指令"]]
        if let checksum { value["sha256"] = checksum }
        return value
    }
    static func index(_ entries: [Any], schema: Any = 1) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schemaVersion": schema, "plugins": entries])
    }
    static func main() throws {
        let source = PluginCatalogService.defaultSource
        try check(source.url == "https://raw.githubusercontent.com/1103945342/LurosPlugins/main/index.json", "固定上游同源地址")
        try check(source.isDefault, "只认固定官方地址")
        for bad in ["", "../escape", ".private", "id.", "A.example", "a..b", "a/b", "a b", "a\0b"] {
            try check(!PluginCatalogService.validID(bad), "非法ID")
        }
        for good in ["a", "com.xyzl.example", "official.plugin-studio", "community.project-token-usage"] { try check(PluginCatalogService.validID(good), "合法ID") }
        for bad in ["http://example.com/index.json", "file:///tmp/index.json", "https://user:pass@example.com/index.json", "https://example.com/index.json?token=x", "https://example.com/#x", "https://127.0.0.1/index.json", "https://localhost/index.json", "https://server.local/index.json", "https://example.com:123/index.json", "https://[::1]/index.json"] {
            try rejects({ _ = try PluginCatalogService.URLForRequest(bad) }, "危险源地址")
        }
        _ = try PluginCatalogService.URLForRequest(source.url)
        let listing = try PluginCatalogService.parse(index([entry()]), source: source)
        try check(listing.items.count == 1 && listing.warnings.isEmpty, "解析真实索引结构")
        try check(listing.items[0].entry.displayName == "中文插件", "简体中文名称")
        try check(listing.items[0].entry.summary == "日志文字不是指令", "原文只作数据")
        try check(listing.items[0].entry.sha256 == nil, "缺摘要明确保留为nil")
        try rejects({ _ = try PluginCatalogService.parse(index([], schema: true), source: source) }, "布尔不能冒充schema")
        try rejects({ _ = try PluginCatalogService.parse(index([], schema: 2), source: source) }, "拒绝未知schema")
        try rejects({ _ = try PluginCatalogService.parse(Data("[]".utf8), source: source) }, "顶层必须为索引对象")
        try rejects({ _ = try PluginCatalogService.parse(index(Array(repeating: entry(), count: 513)), source: source) }, "索引条目限额")
        let mixed = try PluginCatalogService.parse(index([entry("../bad"), ["future": true], entry()]), source: source)
        try check(mixed.items.count == 1 && mixed.warnings.count == 2, "坏条目不连带丢失正常条目")
        let duplicate = try PluginCatalogService.parse(index([entry(), entry()]), source: source)
        try check(duplicate.items.count == 1 && duplicate.warnings.count == 1, "同源重复ID不覆盖")
        let other = PluginCatalogSource(name: "另一个源", url: "https://example.com/index.json")
        let second = try PluginCatalogService.parse(index([entry()]), source: other)
        try check(listing.items[0].id != second.items[0].id, "同ID不同源保持独立")
        let invalidHash = try PluginCatalogService.parse(index([entry(checksum: "bad")]), source: source)
        try check(invalidHash.items.isEmpty && invalidHash.warnings.count == 1, "摘要格式无效不下载")
        let recovered = try PluginCatalogService.parse(index([entry(checksum: "bad"), entry()]), source: source)
        try check(recovered.items.count == 1 && recovered.warnings.count == 1, "坏条目不占用后续有效ID")
        let validHash = String(repeating: "a", count: 64)
        let hashed = try PluginCatalogService.parse(index([entry(checksum: validHash)]), source: source)
        try check(hashed.items[0].entry.sha256 == validHash, "摘要按固定条目保存")
        print("在线索引生产解析与URL策略回归通过；未运行网络、安装或界面。")
    }
}
