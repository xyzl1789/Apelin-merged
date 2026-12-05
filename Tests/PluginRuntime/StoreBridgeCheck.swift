import Foundation

// 仅供 Xcode 对 iOS 两架构直接类型检查；不执行，不把解析当成此门禁通过。
func checkPluginStoreBridge(root: URL, prepared: APPreparedPlugin, record: APPluginRecord) throws {
    var preparationError: NSError?
    let _: APPreparedPlugin? = APPreparePluginAtURL(root, &preparationError)
    let store: APPluginStore = try APPluginStore(dataRoot: root, create: false)
    let listing: APPluginListing = try store.readListing()
    let candidate: APPluginRecord? = try store.snapshot(identifier: prepared.identifier)
    let _: Void = try store.install(prepared, replacing: candidate)
    let _: Void = try store.authorize(record, reviewedDigest: record.reviewDigest, capabilities: record.requestedCapabilities)
    let _: Void = try store.disable(record)
    let _: Void = try store.validate(record)
    let _: Void = try store.remove(record)
    let _: APPreparedPlugin = try store.authorizedPlugin(for: record)
    let _: [String: Data]? = try store.panelFiles(for: record)
    let _: [APPluginRecord] = listing.records
    let _: [String] = listing.warnings
    let _: String = record.authorizationRevision
    let _: Bool = record.isEnabled
}
