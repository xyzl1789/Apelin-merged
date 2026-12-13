import ApelinProtocol
import Foundation

/// 使用真实协议模型的旧数据兼容回归；无磁盘、授权或真实插件副作用。
@main
enum PluginSelectedModelsCheck {
    static func main() throws {
        let decoder = JSONDecoder()
        let old = try decoder.decode(PluginStateEntry.self, from: Data(#"{"id":"sample","enabled":true,"nativeGranted":true}"#.utf8))
        precondition(old.nativeGranted == true && !old.hasCurrentNativeGrant)
        var current = old
        current.nativeGrantRevision = PluginStateEntry.currentNativeGrantRevision
        precondition(current.hasCurrentNativeGrant)
        current.nativeGranted = false
        precondition(!current.hasCurrentNativeGrant)
        current.nativeGranted = true
        current.nativeGrantRevision = 999
        precondition(!current.hasCurrentNativeGrant)
        let legacyPanel = try decoder.decode(PluginUIManifest.self, from: Data(#"{"entry":"ui/index.html"}"#.utf8))
        precondition(!legacyPanel.prefersFullScreen)
        precondition(PluginUIManifest(entry: "ui/index.html", presentation: "FullScreen").prefersFullScreen)
        precondition(!PluginUIManifest(entry: "ui/index.html", presentation: "unknown").prefersFullScreen)
        let oldBar = try decoder.decode(PluginNavBarItem.self, from: Data(#"{"pluginID":"sample","itemID":"one","screen":"*","position":"right","kind":"icon","title":"按钮","order":0}"#.utf8))
        precondition(oldBar.iconSize == nil && oldBar.spacing == nil)
        let item = PluginNavBarItem(pluginID: "sample", itemID: "one", title: "按钮", iconSize: 23, spacing: -2)
        let decoded = try decoder.decode(PluginNavBarItem.self, from: JSONEncoder().encode(item))
        precondition(decoded == item && decoded.iconSize == 23 && decoded.spacing == -2)
        let binding = PluginAgentHostBinding(pluginID: "sample", version: "1",
            contentDigest: String(repeating: "a", count: 64), instanceID: UUID())
        let legacyCatalog = PluginAgentHostCatalogEntry(binding: binding, tools: [], hooks: [], petActions: [])
        let bytes = try JSONEncoder().encode(legacyCatalog)
        let oldCatalog = try decoder.decode(PluginAgentHostCatalogEntry.self, from: bytes)
        precondition(oldCatalog.petBubble == nil)
        let source = AgentPluginBinding(pluginID: binding.pluginID, version: binding.version,
            reviewDigest: binding.contentDigest, instanceID: binding.instanceID, source: .jsHost)
        let bubble = AgentPluginPetBubble(binding: source, text: "中文气泡", duration: 15, expiresUptime: 115)
        try bubble.validate()
        let catalog = PluginAgentHostCatalogEntry(binding: binding, tools: [], hooks: [], petActions: [], petBubble: bubble)
        let decodedCatalog = try decoder.decode(PluginAgentHostCatalogEntry.self, from: JSONEncoder().encode(catalog))
        precondition(decodedCatalog == catalog && decodedCatalog.petBubble?.expiresUptime == 115)
        print("插件选定模型回归通过：旧授权不扩权、全屏默认兼容、工具栏样式、气泡目录兼容与固定期限往返。")
    }
}
