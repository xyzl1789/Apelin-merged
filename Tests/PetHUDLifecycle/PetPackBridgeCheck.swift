import Foundation

// 在 Xcode 环境只作类型检查，不执行。锁定 NSError/nil 快照约定、Swift 名称及字节封装。
// 本机旧 Swift 无法作 iOS 类型检查，不能用语法解析代替这里的门禁。
func checkPetPackBridge(root: URL, prepared: LPPreparedPetPack, record: LPPetPackRecord) throws {
    let store: LPPetPackStore = try LPPetPackStore(dataRoot: root, create: false)
    let listing: LPPetPackListing = try store.readListing()
    let candidate: LPPetPackRecord? = try store.snapshot(identifier: prepared.identifier)
    let _: Void = try store.install(prepared, replacing: candidate)
    let _: Void = try store.validate(record)
    let _: Void = try store.remove(record)
    let exported: LPTemporaryPetPackExport = try store.export(record, temporaryRoot: root)
    let _: URL = exported.fileURL
    let _: Bool = exported.finish()
    let _: [LPPetPackRecord] = listing.records
    let _: [String] = listing.warnings
}
