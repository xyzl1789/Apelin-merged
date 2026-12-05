import Foundation

// 只由 Xcode 对 iOS 双架构真实类型检查，锁定新管理接口和 Swift 导入名。
func checkPluginManagementBridge(root: URL, prepared: APPreparedPlugin, record: APPluginRecord) throws {
    let store = try APPluginStore(dataRoot: root, create: false)
    let session = APPluginManagementSession(store: store)
    let imported: APPluginManagementReview = try session.reviewImport(prepared)
    let authorized: APPluginManagementReview = try session.reviewRecord(record, action: .authorize)
    let _: APPluginManagementReview = try session.reviewRecord(record, action: .disable)
    let _: APPluginManagementReview = try session.reviewRecord(record, action: .remove)
    let _: APPluginManagementAction = imported.action
    let _: String = imported.version
    let _: String = imported.reviewDigest
    let _: [String] = imported.requestedCapabilities
    let _: APPluginRecord? = imported.previousRecord
    let outcome: APPluginManagementOutcome = try session.commit(authorized)
    let _: APPluginRecord? = outcome.record
    let _: Bool = outcome.isRemoved
}
