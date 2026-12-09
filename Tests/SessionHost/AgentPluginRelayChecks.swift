import ApelinCore
import ApelinProtocol
import Foundation

private final class PluginRelayClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 100
    func read() -> TimeInterval { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

/// 直接测试生产邮箱；不连接 App、脚本或系统服务，没有文件或审批副作用。
@MainActor
func pluginRelayChecks() async throws {
    let clock = PluginRelayClock(), relay = AgentPluginRelay(now: { clock.read() })
    let epoch = UUID(), session = UUID().uuidString
    let binding = AgentPluginBinding(pluginID: "test.plugin", version: "1", reviewDigest: String(repeating: "a", count: 64), instanceID: UUID())
    let instance = AgentPluginInstance(binding: binding, toolsJSON: "[]", hooks: [.preToolUse])
    var sequence: UInt64 = 0
    func response(_ instances: [AgentPluginInstance] = []) async throws -> AgentPluginSyncResponse {
        sequence += 1
        return try await relay.sync(.init(epoch: epoch, sequence: sequence, instances: instances))
    }
    func sync(_ instances: [AgentPluginInstance] = []) async throws -> [AgentPluginClaim] {
        try await response(instances).claims
    }
    func call() -> AgentPluginInvocation {
        .init(sessionID: session, toolCallID: "call-one", binding: binding, member: "PreToolUse", hook: .preToolUse, argumentsJSON: #"{"tool":"file_read","arguments":{"path":"a"}}"#)
    }
    func claim(_ request: AgentPluginInvocation) async throws -> AgentPluginClaim {
        for _ in 0 ..< 1000 {
            let claims = try await sync([instance])
            if let found = claims.first(where: { $0.invocation == request }) { return found }
            await Task.yield()
        }
        throw ApelinError(.unavailable, "回归未能领取已入队请求")
    }
    for operation: AppOperation in [.agentPluginSync, .agentPluginReply] {
        check(!CallerPolicy.allows(.worker(.agent, instance: session), operation), "Agent 不能发布快照、领取或伪造结果")
        check(CallerPolicy.allows(.app, operation), "仅应用可发布和回传插件数据")
    }
    let empty = await relay.catalog()
    check(empty.isEmpty, "无主应用心跳时不提供插件")
    _ = try await sync([instance])
    let live = await relay.catalog()
    check(live == [instance], "只提供明确发布的运行实例")
    await expectErrorAsync("旧心跳序号不可重放") { _ = try await relay.sync(.init(epoch: epoch, sequence: sequence, instances: [instance])) }
    await expectErrorAsync("活动主应用不能被另一代次接管") { _ = try await relay.sync(.init(epoch: UUID(), sequence: 1, instances: [instance])) }

    let first = call(), running = Task { try await relay.dispatch(first, taskID: "task", approvalSequence: 2) }
    let taken = try await claim(first)
    let pendingResponse = try await response([instance])
    check(pendingResponse.liveClaimIDs?.contains(taken.claimID) == true, "已领取的原claim仍等待时只报告存活，不重新领取")
    check(pendingResponse.claims.isEmpty, "存活快照不是再次派发许可")
    let again = try await sync([instance])
    check(again.isEmpty, "已领取请求不能再次领取")
    let result = #"{"blocked":false,"annotations":[]}"#
    try await relay.reply(.init(epoch: epoch, claim: taken, resultJSON: result, failure: nil))
    await expectErrorAsync("回复只可消费一次") { try await relay.reply(.init(epoch: epoch, claim: taken, resultJSON: result, failure: nil)) }
    let received = try await running.value
    check(received == result, "合法一次性回复返回原结果")
    let finishedResponse = try await response([instance])
    check(finishedResponse.liveClaimIDs?.contains(taken.claimID) == false, "已回复claim从存活清单撤下，不能续执行")
    await expectErrorAsync("同一输入请求 ID 不能重新执行") { _ = try await relay.dispatch(first, taskID: "task", approvalSequence: 2) }

    let badCall = call(), badRun = Task { try await relay.dispatch(badCall, taskID: "task", approvalSequence: 2) }
    let badClaim = try await claim(badCall)
    await expectErrorAsync("伪造来源／改参数结果被拒绝") { try await relay.reply(.init(epoch: epoch, claim: badClaim, resultJSON: #"{"blocked":false,"annotations":[],"arguments":{}}"#, failure: nil)) }
    await expectErrorAsync("坏结果之后也不能修正重放同一领取") { try await relay.reply(.init(epoch: epoch, claim: badClaim, resultJSON: result, failure: nil)) }
    await expectErrorAsync("坏结果不会作为成功返回") { _ = try await badRun.value }

    let canceled = call(), canceledRun = Task { try await relay.dispatch(canceled, taskID: "task", approvalSequence: 2) }
    let canceledClaim = try await claim(canceled)
    await relay.cancel(sessionID: session)
    let stoppedResponse = try await response([instance])
    check(stoppedResponse.liveClaimIDs?.contains(canceledClaim.claimID) == false, "原会话停止立即撤销已领取claim的存活证据")
    await expectErrorAsync("用户停止后丢弃旧回复") { try await relay.reply(.init(epoch: epoch, claim: canceledClaim, resultJSON: result, failure: nil)) }
    await expectErrorAsync("用户停止结束原派发") { _ = try await canceledRun.value }
    await expectErrorAsync("停止时尚未入队的旧批准也不可派发") { _ = try await relay.dispatch(call(), taskID: "task", approvalSequence: 2) }
    await relay.beginInput(sessionID: session, taskID: "task", through: 1)
    await expectErrorAsync("新输入之后仍不能消费截断线以前的批准") { _ = try await relay.dispatch(call(), taskID: "task", approvalSequence: 1) }

    let withdrawn = call(), withdrawnRun = Task { try await relay.dispatch(withdrawn, taskID: "task", approvalSequence: 2) }
    let withdrawnClaim = try await claim(withdrawn)
    let withdrawnResponse = try await response()
    check(withdrawnResponse.liveClaimIDs?.contains(withdrawnClaim.claimID) == false, "插件撤销同时撤下在途claim，不等待截止时间")
    await expectErrorAsync("实例从快照撤销后旧回复不可用") { try await relay.reply(.init(epoch: epoch, claim: withdrawnClaim, resultJSON: result, failure: nil)) }
    await expectErrorAsync("实例撤销结束原派发") { _ = try await withdrawnRun.value }

    _ = try await sync([instance])
    let expired = call(), expiredRun = Task { try await relay.dispatch(expired, taskID: "task", approvalSequence: 2) }
    let expiredClaim = try await claim(expired)
    clock.advance(9)
    await expectErrorAsync("过期输入不再接受迟到结果") { try await relay.reply(.init(epoch: epoch, claim: expiredClaim, resultJSON: result, failure: nil)) }
    await expectErrorAsync("过期派发失败关闭") { _ = try await expiredRun.value }
    let stale = await relay.catalog()
    check(stale.isEmpty, "旧心跳不能继续提供工具")
    let nextEpoch = UUID()
    _ = try await relay.sync(.init(epoch: nextEpoch, sequence: 1, instances: []))
    clock.advance(4)
    await expectErrorAsync("已退役主应用代次不会在后来恢复") { _ = try await relay.sync(.init(epoch: epoch, sequence: sequence + 1, instances: [instance])) }
}
