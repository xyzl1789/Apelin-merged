import Foundation

// 仅供 Xcode 的真实 iOS 双架构类型检查；不执行，不代替生产宿主验收。
func checkPluginHostBridge(store: APPluginStore, record: APPluginRecord) throws {
    let client = APPluginHostClient(store: store, record: record)
    let _: Void = try client.start()
    let _: Void = try client.validateRunning()
    let _: String = client.toolDescriptorsJSON
    let _: [String] = client.hookEvents
    let _: String = try client.callTool("fixture", argumentsJSON: "{}")
    let _: String = try client.runHook("PreToolUse", payloadJSON: "{}")
    let _: String = try client.readUISnapshot()
    let _: String = try client.invokeUI("composer", target: "fixture", revision: 1, payloadJSON: "{}")
    let _: String = try client.invokeUIPanelMessage("echo", payloadJSON: "null")
    let _: Bool = APPluginValidateUISnapshot("{}", record.identifier, record.reviewDigest)
    client.revoke()
    let _: Void = try client.stop()
    let _: Int32 = APPluginHostMain()
}
