import Foundation
import UIKit

/// 与认证服务通道一致的 JSON 预算；还要预留父端 {value:结果} 的一层与十字节。
enum PluginNativeJSONBudget {
    static let maximumNodes = 4096
    static let maximumDepth = 16
    static let serviceEnvelopeBytes = Data("{\"value\":}".utf8).count
    static let maximumValueBytes = 64 * 1024 - serviceEnvelopeBytes

    static func nodeCount(_ value: Any, depth: Int = 1) -> Int? {
        var remaining = maximumNodes
        guard walk(value, depth: depth, remaining: &remaining) else { return nil }
        return maximumNodes - remaining
    }

    private static func walk(_ value: Any, depth: Int, remaining: inout Int) -> Bool {
        guard depth <= maximumDepth, remaining > 0 else { return false }
        remaining -= 1
        if let object = value as? [String: Any] {
            for child in object.values where !walk(child, depth: depth + 1, remaining: &remaining) { return false }
            return true
        }
        if let array = value as? [Any] {
            for child in array where !walk(child, depth: depth + 1, remaining: &remaining) { return false }
            return true
        }
        if let number = value as? NSNumber { return number.doubleValue.isFinite }
        return value is String || value is NSNull
    }
}

/// Luros v1.0.8 事件仅接受本会话生成的 {id, payload}；保存 JSON 字节，不保留 UIKit 对象。
/// 本层每实例至多 256 条／512 KiB 完整 JSON；执行器另有 256 条／512 KiB 载荷预算。
/// 两层合计至多 512 条；执行器的有界 ID／信封及对象开销另计，这不是堆内存硬上限。
/// 同一 60 Hz 时间片最多 32 条，单个响应连同信封至多 64 KiB；超预算只舍弃新事件，不撤销实例。
struct PluginNativeEventBuffer {
    static let maximumQueueCount = 256
    static let maximumQueueBytes = 512 * 1024
    static let maximumFrameCount = 32
    static let maximumResponseBytes = 64 * 1024
    private static let envelopeBytes = Data("{\"events\":[]}".utf8).count + PluginNativeJSONBudget.serviceEnvelopeBytes
    private struct PendingEvent {
        let identifier: String
        let bytes: Data
        let nodes: Int
    }
    private var pending: [PendingEvent] = []
    private var pendingBytes = 0
    private var frame: Int64 = -1
    private var frameCount = 0

    var isEmpty: Bool { pending.isEmpty }

    mutating func append(_ events: [[AnyHashable: Any]]) {
        for event in events.prefix(Self.maximumQueueCount) {
            guard pending.count < Self.maximumQueueCount else { break }
            // 顶层不能夹带插件 ID、摘要、实例或其他外部身份；payload 仅是事件数据。
            guard event.count == 2, let identifier = event["id"] as? String,
                  !identifier.isEmpty, identifier.utf8.count <= 96, !identifier.contains("\0"),
                  event["payload"] != nil,
                  let nodes = PluginNativeJSONBudget.nodeCount(event, depth: 3),
                  nodes <= PluginNativeJSONBudget.maximumNodes - 3,
                  APNativeJSON(event, UInt(Self.maximumResponseBytes - Self.envelopeBytes)),
                  let bytes = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]),
                  bytes.count <= Self.maximumQueueBytes - pendingBytes else { continue }
            pending.append(PendingEvent(identifier: identifier, bytes: bytes, nodes: nodes))
            pendingBytes += bytes.count
        }
    }

    mutating func takeFrame(at uptime: TimeInterval) -> [[AnyHashable: Any]] {
        guard uptime.isFinite, uptime >= 0, uptime < Double(Int64.max) / 60 else { return [] }
        let currentFrame = Int64((uptime * 60).rounded(.down))
        if currentFrame != frame { frame = currentFrame; frameCount = 0 }
        var result: [[AnyHashable: Any]] = []
        var responseBytes = Self.envelopeBytes
        var responseNodes = 3 // 服务 value 外层、结果对象、events 数组三个容器。
        var consumed = 0
        for queued in pending {
            guard frameCount + result.count < Self.maximumFrameCount else { break }
            let addition = queued.bytes.count + (result.isEmpty ? 0 : 1)
            guard addition <= Self.maximumResponseBytes - responseBytes,
                  queued.nodes <= PluginNativeJSONBudget.maximumNodes - responseNodes else { break }
            guard let event = try? JSONSerialization.jsonObject(with: queued.bytes) as? [AnyHashable: Any] else { break }
            result.append(event)
            responseBytes += addition
            responseNodes += queued.nodes
            consumed += 1
        }
        if consumed > 0 {
            pendingBytes -= pending.prefix(consumed).reduce(0) { $0 + $1.bytes.count }
            pending.removeFirst(consumed)
            frameCount += consumed
        }
        return result
    }

    mutating func remove(identifier: String) {
        pending.removeAll { $0.identifier == identifier }
        pendingBytes = pending.reduce(0) { $0 + $1.bytes.count }
    }

    mutating func removeAll() {
        pending.removeAll()
        pendingBytes = 0
        // 回收资源不能重置当前时间片额度，否则连续 restore 能绕过每帧 32 条上限。
    }
}

/// 一次真实记录、宿主和票据绑定；只读宿主的原子 isRevoked，不取得宿主执行锁。
final class PluginNativeInstanceGate: @unchecked Sendable {
    let record: InstalledPlugin
    let ticket: UUID
    private weak var client: APPluginHostClient?
    private let lock = NSLock()
    private var invalidated = false
    private var allowed = false
    private var session: APPluginNativeSession?
    private var petActions: [String: Data] = [:]
    private var petBubbles: [(text: String, duration: Double)] = []
    @MainActor private var eventBuffer = PluginNativeEventBuffer()

    init(record: InstalledPlugin, client: APPluginHostClient, ticket: UUID) {
        self.record = record
        self.client = client
        self.ticket = ticket
    }

    var isLive: Bool {
        let owner = client
        lock.lock()
        let current = !invalidated
        lock.unlock()
        return current && owner.map { !$0.isRevoked } == true
    }

    var canExecute: Bool {
        let owner = client
        lock.lock()
        let current = !invalidated && allowed
        let native = session
        lock.unlock()
        return current && owner.map { !$0.isRevoked } == true && native.map { !$0.isRevoked } == true
    }

    /// 只记录 attach 时的人工许可，不会因后续 requestGrant 或通知自动升级旧实例。
    var hasNativeGrant: Bool {
        lock.lock(); defer { lock.unlock() }
        return allowed
    }

    @MainActor @discardableResult
    func attach(_ value: APPluginNativeSession, granted: Bool) -> Bool {
        guard isLive else { value.revoke(); return false }
        lock.lock()
        guard !invalidated, session == nil else { lock.unlock(); value.revoke(); return false }
        session = value
        allowed = granted
        lock.unlock()
        guard isLive else { revoke(); return false }
        return true
    }

    func registerPetAction(_ data: Data, identifier: String) -> Bool {
        guard isLive, data.count <= 4096, !identifier.isEmpty,
              identifier.utf8.count <= 96, !identifier.contains("\0") else { return false }
        lock.lock(); defer { lock.unlock() }
        guard !invalidated, petActions.count < 32, petActions[identifier] == nil else { return false }
        petActions[identifier] = data
        return true
    }

    func petActionDescriptors() -> [Data] {
        guard isLive else { return [] }
        lock.lock()
        let current = invalidated ? [] : petActions.keys.sorted().compactMap { petActions[$0] }
        lock.unlock()
        return isLive ? current : []
    }

    func enqueuePetBubble(text: String, duration: Double) -> Bool {
        guard isLive, text.utf16.count <= 160, !text.contains("\0"),
              duration.isFinite, (1.5 ... 8).contains(duration) else { return false }
        lock.lock(); defer { lock.unlock() }
        guard !invalidated, petBubbles.count < 8 else { return false }
        petBubbles.append((text, duration))
        return true
    }

    func takePetBubbles() -> [(text: String, duration: Double)] {
        guard isLive else { return [] }
        lock.lock()
        let current = invalidated ? [] : petBubbles
        petBubbles.removeAll()
        lock.unlock()
        return isLive ? current : []
    }

    /// 任意线程先永久关栅栏；不持锁调用执行器，也不等主线程或宿主 IPC。
    func revoke() {
        lock.lock()
        invalidated = true
        allowed = false
        petActions.removeAll()
        petBubbles.removeAll()
        let current = session
        lock.unlock()
        current?.revoke()
    }

    @MainActor func restore() {
        revoke()
        eventBuffer.removeAll()
        lock.lock()
        let current = session
        session = nil
        lock.unlock()
        current?.restore()
    }

    @MainActor func execute(_ operation: String, payload: [AnyHashable: Any]) -> Any? {
        guard canExecute else { return nil }
        lock.lock()
        let current = session
        lock.unlock()
        do {
            let value = try current?.executeOperation(operation, payload: payload)
            // restore 只回收原生资源，不撤销 JS 实例；不向其交付旧排队事件。
            if operation == "restore" {
                eventBuffer.removeAll()
            } else if (operation == "unsubscribe" || operation == "unhook"), let identifier = payload["id"] as? String {
                eventBuffer.remove(identifier: identifier)
            }
            return canExecute ? value : nil
        } catch {
            return nil
        }
    }

    @MainActor func events() -> [[AnyHashable: Any]]? {
        guard canExecute else { eventBuffer.removeAll(); return nil }
        lock.lock()
        let current = session
        lock.unlock()
        // 有积压时不提前 drain：先交付已接受的 FIFO，再让执行器自身的有界队列接背压。
        if eventBuffer.isEmpty {
            let incoming = current?.drainEvents() ?? []
            guard canExecute else { eventBuffer.removeAll(); return nil }
            eventBuffer.append(incoming)
        }
        let result = eventBuffer.takeFrame(at: ProcessInfo.processInfo.systemUptime)
        guard canExecute else { eventBuffer.removeAll(); return nil }
        return result
    }
}

/// 仅使用主应用显式注册的弱根；Policy 自动过滤认证、审批与凭据子树。
@MainActor
final class PluginNativeCoordinator {
    static let shared = PluginNativeCoordinator()
    let permissions = APPluginNativePermissions(defaults: .standard)
    private let roots = NSHashTable<UIView>.weakObjects()
    private var instances: [UUID: PluginNativeInstanceGate] = [:]
    private var permissionObserver: NSObjectProtocol?

    private init() {
        permissionObserver = NotificationCenter.default.addObserver(
            forName: .APPluginNativePermissionsDidChange, object: permissions, queue: .main
        ) { [weak self] _ in
            // .main 已保证回调队列；同步关闭旧快照，不留 Task 延后撤销的窗口。
            MainActor.assumeIsolated { self?.revokeInvalidGrants() }
        }
    }

    func registerRoot(_ view: UIView) {
        guard !APNativeProtectedObject(view), roots.count < 64 else { return }
        roots.add(view)
    }

    func bind(record: InstalledPlugin, client: APPluginHostClient, ticket: UUID) -> PluginNativeInstanceGate {
        let gate = PluginNativeInstanceGate(record: record, client: client, ticket: ticket)
        attach(gate)
        return gate
    }

    func attach(_ gate: PluginNativeInstanceGate) {
        let record = gate.record
        guard record.enabled, record.capabilities.contains("native"), gate.isLive else { return }
        // attach 幂等；同一 ticket 的不同对象不允许替换／接管旧会话。
        if let existing = instances[gate.ticket] {
            if existing !== gate { gate.revoke() }
            return
        }
        guard instances.count < 4 else { gate.revoke(); return }
        let granted = permissions.hasGrant(for: record.native)
        let session = APPluginNativeSession(
            pluginIdentifier: record.identifier, reviewDigest: record.reviewDigest, instanceID: gate.ticket.uuidString,
            roots: { [weak self, weak gate] in
                MainActor.assumeIsolated {
                    guard gate?.canExecute == true else { return [] }
                    return self?.roots.allObjects.filter { !APNativeProtectedObject($0) } ?? []
                }
            },
            // 仅同步 gate／无锁宿主撤销快照；不读偏好、不验证文件、不等待 IPC。
            authorization: { [weak gate] in gate?.canExecute == true }
        )
        guard gate.attach(session, granted: granted), gate.isLive else { session.revoke(); return }
        instances[gate.ticket] = gate
    }

    /// 参数和返回仅在这里转换 JSON；父 IO 队列已验证真实记录，返回后仍须复核。
    func request(_ gate: PluginNativeInstanceGate, operation: String, payloadJSON: Data) -> Data? {
        guard gate.isLive, instances[gate.ticket] === gate, payloadJSON.count <= 64 * 1024,
              operation.utf8.count <= 32,
              let payload = try? JSONSerialization.jsonObject(with: payloadJSON) as? [AnyHashable: Any],
              payload["pluginID"] == nil, payload["reviewDigest"] == nil, payload["instanceID"] == nil else { return nil }
        let granted = permissions.hasGrant(for: gate.record.native)
        // 曾获许可的实例一旦失去许可即永久退出，之后重新人工授权也不复活旧 gate。
        if gate.hasNativeGrant && !granted { retire(gate); return nil }
        let value: Any?
        if operation == "requestGrant" {
            guard payload.isEmpty else { return nil }
            // 只返回本实例启动时已绑定的人工授权快照；后来新授权须重启实例才生效。
            value = granted && gate.hasNativeGrant
        } else if operation == "events" {
            guard payload.isEmpty else { return nil }
            if !gate.hasNativeGrant {
                // 声明 native 但从未使用／获批的活插件仍可运行其他能力，不能每 tick 被杀。
                value = ["events": [[AnyHashable: Any]]()]
            } else {
                guard granted, gate.canExecute, let events = gate.events() else { return nil }
                value = ["events": events]
            }
        } else {
            guard granted, gate.canExecute else { return nil }
            value = gate.execute(operation, payload: payload)
        }
        guard gate.isLive, instances[gate.ticket] === gate, let value,
              let nodes = PluginNativeJSONBudget.nodeCount(value), nodes < PluginNativeJSONBudget.maximumNodes,
              APNativeJSON(value, UInt(PluginNativeJSONBudget.maximumValueBytes)),
              let bytes = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]),
              bytes.count <= PluginNativeJSONBudget.maximumValueBytes, gate.isLive else { return nil }
        return bytes
    }

    func retire(_ gate: PluginNativeInstanceGate) {
        gate.restore()
        if instances[gate.ticket] === gate { instances.removeValue(forKey: gate.ticket) }
    }

    func revoke(identifier: String) {
        let targets = instances.values.filter { $0.record.identifier == identifier }
        for gate in targets { retire(gate) }
    }

    func revokeAll() {
        let targets = Array(instances.values)
        for gate in targets { retire(gate) }
    }

    func refreshGrants() {
        revokeInvalidGrants()
    }

    private func revokeInvalidGrants() {
        // 从未获批的声明实例不在这里被误杀；从未获批也不能因通知自动取得执行许可。
        let expired = instances.values.filter {
            !$0.isLive || ($0.hasNativeGrant && !permissions.hasGrant(for: $0.record.native))
        }
        for gate in expired { retire(gate) }
    }
}
