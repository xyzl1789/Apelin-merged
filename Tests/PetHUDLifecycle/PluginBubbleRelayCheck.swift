import ApelinCore
import ApelinProtocol
import Foundation

private final class BubbleClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 100
    func read() -> TimeInterval { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: TimeInterval) { lock.lock(); value += seconds; lock.unlock() }
}

/// 真实生产邮箱的可控时钟回归，无网络、文件、实际插件、会话审批或系统副作用。
@main
enum PluginBubbleRelayCheck {
    static func main() async throws {
        let clock = BubbleClock(), relay = AgentPluginRelay(now: { clock.read() })
        let epoch = UUID()
        let binding = AgentPluginBinding(pluginID: "test.plugin", version: "1", reviewDigest: String(repeating: "a", count: 64), instanceID: UUID())
        let instance = AgentPluginInstance(binding: binding, toolsJSON: "[]", hooks: [])
        let other = AgentPluginBinding(pluginID: "other.plugin", version: "1", reviewDigest: String(repeating: "b", count: 64), instanceID: UUID())
        var sequence: UInt64 = 0
        func bubble(binding: AgentPluginBinding, id: UUID = UUID(), text: String = "合成中文气泡", duration: Double = 8, expires: Double? = nil) -> AgentPluginPetBubble {
            .init(binding: binding, id: id, text: text, duration: duration, expiresUptime: expires ?? (clock.read() + duration))
        }
        func sync(_ event: AgentPluginPetBubble?, instances: [AgentPluginInstance]? = nil) async throws {
            sequence += 1
            _ = try await relay.sync(.init(epoch: epoch, sequence: sequence, instances: instances ?? [instance], petBubble: event))
        }
        func require(_ value: Bool, _ text: String = "插件气泡断言失败") { precondition(value, text) }
        func rejected(_ reason: String, _ work: () async throws -> Void) async {
            do { try await work(); preconditionFailure(reason) } catch {}
        }
        require(await relay.petBubble() == nil)
        let event = bubble(binding: binding)
        try event.validate()
        try await sync(event)
        var view = await relay.petBubble()
        precondition(view?.event == event && view?.leaseExpiresUptime == 103)
        await rejected("旧序号不续租或重新发布") {
            _ = try await relay.sync(.init(epoch: epoch, sequence: sequence, instances: [instance], petBubble: event))
        }
        await rejected("另一epoch不能夺取仍新鲜来源") {
            _ = try await relay.sync(.init(epoch: UUID(), sequence: sequence + 10, instances: [instance], petBubble: event))
        }
        await rejected("同事件改文本被拒绝") { try await sync(bubble(binding: binding, id: event.id, text: "改写", expires: event.expiresUptime)) }
        await rejected("同事件改到期被拒绝") { try await sync(bubble(binding: binding, id: event.id, expires: event.expiresUptime + 1)) }
        await rejected("未发布实例不能声明气泡来源") { try await sync(bubble(binding: other)) }
        let changedVersion = AgentPluginBinding(pluginID: binding.pluginID, version: "2", reviewDigest: binding.reviewDigest, instanceID: binding.instanceID)
        let changedDigest = AgentPluginBinding(pluginID: binding.pluginID, version: binding.version, reviewDigest: String(repeating: "c", count: 64), instanceID: binding.instanceID)
        let changedTicket = AgentPluginBinding(pluginID: binding.pluginID, version: binding.version, reviewDigest: binding.reviewDigest, instanceID: UUID())
        for foreign in [changedVersion, changedDigest, changedTicket] {
            await rejected("同插件其他版本/摘要/实例也不匹配本次目录") { try await sync(bubble(binding: foreign)) }
        }
        clock.advance(2)
        try await sync(event)
        view = await relay.petBubble()
        precondition(view?.event.expiresUptime == 108 && view?.leaseExpiresUptime == 105, "心跳只续三秒来源租约，不延长固定事件")
        clock.advance(3.1)
        require(await relay.petBubble() == nil, "主应用失联三秒即撤下，不沿用HUD八秒租约")
        await rejected("同事件不能在来源失联后被高seq复活") { try await sync(event) }
        let replacement = bubble(binding: binding)
        try await sync(replacement)
        require(await relay.petBubble()?.event == replacement, "新的原生事件可在重新核对实例后发布")
        try await sync(nil)
        require(await relay.petBubble() == nil, "显式撤销")
        await rejected("撤销后重放原事件被拒绝") { try await sync(replacement) }
        let removed = bubble(binding: binding)
        try await sync(removed)
        try await sync(nil, instances: [])
        require(await relay.petBubble() == nil, "实例目录清空立即撤销")
        await rejected("重加同实例目录也不能重放被撤事件") { try await sync(removed) }
        let newer = bubble(binding: binding, duration: 0.5)
        try await sync(newer)
        clock.advance(0.6)
        require(await relay.petBubble() == nil, "固定事件到期独立于目录心跳")
        await rejected("过期事件不能续命") { try await sync(newer) }
        for bad in [bubble(binding: binding, text: ""), bubble(binding: binding, text: String(repeating: "长", count: 161)),
                    bubble(binding: binding, text: "提示\u{0}"), bubble(binding: binding, duration: 0.1),
                    bubble(binding: binding, duration: 16), bubble(binding: binding, duration: .nan),
                    bubble(binding: binding, expires: .infinity), bubble(binding: binding, expires: clock.read() + 100)] {
            await rejected("畸形字段/超预算/未来到期拒绝") { try await sync(bad) }
        }
        clock.advance(4)
        let nextEpoch = UUID(), nextEvent = bubble(binding: changedTicket)
        let nextInstance = AgentPluginInstance(binding: changedTicket, toolsJSON: "[]", hooks: [])
        _ = try await relay.sync(.init(epoch: nextEpoch, sequence: 1, instances: [nextInstance], petBubble: nextEvent))
        require(await relay.petBubble()?.event == nextEvent)
        clock.advance(4)
        await rejected("退役epoch即使租约已过也不能恢复") { try await sync(bubble(binding: binding)) }
        // 旧v1同步缺失petBubble可解码为nil，不引入路径/会话或批准参数。
        let legacy = AgentPluginSyncRequest(epoch: UUID(), sequence: 1, instances: [])
        let bytes = try JSONCoding.encode(legacy)
        let decoded = try JSONCoding.decode(AgentPluginSyncRequest.self, from: bytes)
        precondition(decoded.petBubble == nil)
        let payload = String(decoding: try JSONCoding.encode(event), as: UTF8.self)
        precondition(!payload.contains("ownerVerified") && !payload.contains("approvalID") && !payload.contains("sessionID"))
        print("插件气泡生产邮箱回归通过：精确绑定、双期限、撤销、重放、旧epoch与可选协议兼容。")
    }
}
