import Foundation

// 只在具备目标 SDK 的 Xcode 中类型检查；本机不把语法解析冒充桥接通过。
func checkOfficialPetPackBridge(root: URL, prepared: LPPreparedPetPack, record: LPPetPackRecord) throws {
    let store: LPOfficialPetPackStore = try LPOfficialPetPackStore(dataRoot: root, create: false)
    let listing: LPPetPackListing = try store.readListing()
    let candidate: LPPetPackRecord? = try store.snapshot(identifier: prepared.identifier)
    let _: Bool = prepared.officialOverride
    let _: Bool = record.officialOverride
    let _: Void = try store.install(prepared, replacing: candidate)
    let _: Void = try store.validate(record)
    let _: Void = try store.remove(record)
    let _: [LPPetPackRecord] = listing.records
    let _: [String] = listing.warnings
}
