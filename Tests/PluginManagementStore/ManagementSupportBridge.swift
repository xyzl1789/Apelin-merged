import Foundation

// 在 Xcode 环境核对实际 ObjC 桥接，不用语法解析冒充类型检查。
func managementSupportBridge(root: URL, store: APPluginStore, record: APPluginRecord, archive: Data) throws {
    let managed = try APPluginManagementDataStore(dataRoot: root)
    let before = try managed.readDocument()
    let after = try managed.writeJSON(before.json, replacing: before)
    _ = after.json
    let prepared = try store.preparedPlugin(for: record)
    _ = prepared.reviewDigest
    var error: NSError?
    let imported = APPrepareManagedPluginArchive(archive, nil, nil, &error)
    _ = imported?.reviewDigest
    if let export = APExportManagedPlugin(store, record, root, &error) {
        _ = export.url
        try export.finish()
    }
}
