import Foundation
import UIKit

// 仅供具备 Xcode／Swift 6 的环境做真实 iOS 桥接类型检查，不会在应用或本机自动执行。
// 构建时与生产 PluginNativeCoordinator.swift、InstalledPlugin 及真实桥接头一同提供。
@MainActor
func checkPluginNativeCoordinatorBridge(record: InstalledPlugin, client: APPluginHostClient, root: UIView) throws {
    let coordinator = PluginNativeCoordinator.shared
    let permissions: APPluginNativePermissions = coordinator.permissions
    let _: Bool = permissions.hasGrant(for: record.native)
    coordinator.registerRoot(root)
    let gate = PluginNativeInstanceGate(record: record, client: client, ticket: UUID())
    let _: InstalledPlugin = gate.record
    let _: UUID = gate.ticket
    let _: Bool = gate.isLive
    let _: Bool = gate.canExecute
    let _: Bool = gate.registerPetAction(Data("{}".utf8), identifier: "fixture")
    let _: [Data] = gate.petActionDescriptors()
    let _: Bool = gate.enqueuePetBubble(text: "夹具", duration: 2)
    let _: [(text: String, duration: Double)] = gate.takePetBubbles()
    let session = APPluginNativeSession(
        pluginIdentifier: record.identifier, reviewDigest: record.reviewDigest, instanceID: gate.ticket.uuidString,
        roots: { [weak root] in root.map { [$0] } ?? [] }, authorization: { false }
    )
    let _: String = session.pluginIdentifier
    let _: String = session.reviewDigest
    let _: String = session.instanceID
    let _: Bool = session.isRevoked
    let _: Any? = try session.executeOperation("tree", payload: [:])
    let _: [[AnyHashable: Any]] = session.drainEvents()
    let _: Bool = APNativeJSON(["events": []], 65536)
    let _: Bool = APNativeProtectedObject(root)
    coordinator.attach(gate)
    let _: Data? = coordinator.request(gate, operation: "events", payloadJSON: Data("{}".utf8))
    coordinator.retire(gate)
    coordinator.revoke(identifier: record.identifier)
    coordinator.revokeAll()
    gate.revoke()
    gate.restore()
    session.revoke()
    session.restore()
}

// 由未来 iOS 离屏测试入口显式调用；本文件仅通过语法解析不代表以下断言已执行。
func checkPluginNativeEventBufferSemantics() {
    func event(_ index: Int, payload: Any? = nil) -> [AnyHashable: Any] {
        ["id": "fixture_\(index)", "payload": payload ?? index]
    }
    var buffer = PluginNativeEventBuffer()
    buffer.append((0 ..< 256).map { event($0) })
    var identifiers: [String] = []
    for frame in 0 ..< 8 {
        let now = 100 + Double(frame) / 30
        let batch = buffer.takeFrame(at: now)
        precondition(batch.count == 32)
        precondition(buffer.takeFrame(at: now).isEmpty)
        identifiers.append(contentsOf: batch.compactMap { $0["id"] as? String })
    }
    precondition(buffer.isEmpty)
    precondition(identifiers == (0 ..< 256).map { "fixture_\($0)" })

    buffer.append([["id": "bad", "payload": 1, "pluginID": "outside"], ["id": "bad", "reviewDigest": "outside"]])
    precondition(buffer.isEmpty)
    buffer.append([event(0, payload: NSNull()), event(1, payload: String(repeating: "字", count: 30000)), event(2)])
    precondition(buffer.takeFrame(at: 200).count == 2)
    precondition(buffer.isEmpty)

    buffer.append((0 ..< 256).map { event($0, payload: String(repeating: "中", count: 1800)) })
    var largeEvents = 0
    while !buffer.isEmpty {
        let batch = buffer.takeFrame(at: 300 + Double(largeEvents) / 30)
        precondition(!batch.isEmpty && batch.count <= 32)
        let response = try! JSONSerialization.data(withJSONObject: ["value": ["events": batch]], options: [.sortedKeys])
        precondition(response.count <= 65536)
        largeEvents += batch.count
    }
    precondition(largeEvents > 32 && largeEvents < 256)

    buffer.append((0 ..< 32).map { event($0, payload: Array(repeating: 0, count: 500)) })
    var denseEvents = 0
    while !buffer.isEmpty {
        let batch = buffer.takeFrame(at: 1000 + Double(denseEvents) / 30)
        let result: [String: Any] = ["value": ["events": batch]]
        precondition(!batch.isEmpty && PluginNativeJSONBudget.nodeCount(result, depth: 0) != nil)
        denseEvents += batch.count
    }
    precondition(denseEvents == 32)
    buffer.append([event(0)])
    buffer.removeAll()
    precondition(buffer.isEmpty && buffer.takeFrame(at: 2000).isEmpty)

    buffer.append([event(0), event(1), event(2)])
    buffer.remove(identifier: "fixture_1")
    precondition(buffer.takeFrame(at: 2001).compactMap { $0["id"] as? String } == ["fixture_0", "fixture_2"])
    buffer.append((0 ..< 32).map { event($0) })
    precondition(buffer.takeFrame(at: 2002).count == 32)
    buffer.removeAll()
    buffer.append([event(40)])
    precondition(buffer.takeFrame(at: 2002).isEmpty)
    precondition(buffer.takeFrame(at: 2002.1).count == 1)
}

// 未来离屏入口传入未撤销的真实夹具 client；这里只锁定调用与正反例，不宣称已执行。
func checkPluginNativePetBubbleBoundaries(record: InstalledPlugin, client: APPluginHostClient) {
    let gate = PluginNativeInstanceGate(record: record, client: client, ticket: UUID())
    let eightyEmoji = String(repeating: "😀", count: 80)
    precondition(eightyEmoji.utf16.count == 160)
    precondition(gate.enqueuePetBubble(text: eightyEmoji, duration: 8))
    let delivered = gate.takePetBubbles()
    precondition(delivered.count == 1 && delivered[0].text == eightyEmoji && delivered[0].duration == 8)
    precondition(!gate.enqueuePetBubble(text: String(repeating: "😀", count: 81), duration: 8))
    precondition(!gate.enqueuePetBubble(text: "夹具", duration: 8.001))
    precondition(gate.enqueuePetBubble(text: "夹具", duration: 1.5))
    precondition(!gate.enqueuePetBubble(text: "夹具", duration: 1.499))
    precondition(!gate.enqueuePetBubble(text: "夹具", duration: .nan))
    gate.revoke()
    precondition(!gate.enqueuePetBubble(text: "夹具", duration: 8))
}
