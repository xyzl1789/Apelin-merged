import ApelinCore
import ApelinProtocol
import Foundation

/// 有界内存邮箱。主应用心跳不是授权；请求仍由宿主逐次消费原会话批准。
/// 不持久化、不重发已领取请求、不从历史事件恢复，也不运行任何插件代码。
actor AgentPluginRelay {
    private struct Pending {
        let invocation: AgentPluginInvocation
        let deadline: TimeInterval
        var claim: UUID?
        var result: Result<String, ApelinError>?
    }
    private var epoch: UUID?
    private var retired: Set<UUID> = []
    private var sequence: UInt64 = 0
    private var heartbeat: TimeInterval = -.infinity
    private var instances: [AgentPluginInstance] = []
    private var pending: [UUID: Pending] = [:]
    private var seen: Set<UUID> = []
    private var blockedSessions: Set<String> = []
    private var approvalCutoff: [String: UInt64] = [:]
    private var stopLedgerFull = false
    private let now: @Sendable () -> TimeInterval
    init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.now = now }
    private var unavailable: ApelinError { ApelinError(.unavailable, "插件桥未连接、实例已撤销或请求已过期；不会自动重放。") }

    private func fresh() -> Bool { let age = now() - heartbeat; return age >= 0 && age <= 3 }
    func catalog() -> [AgentPluginInstance] { fresh() ? instances : [] }

    func sync(_ request: AgentPluginSyncRequest) throws -> AgentPluginSyncResponse {
        guard request.instances.count <= 4, request.sequence > 0,
              try JSONCoding.encode(request.instances).count <= 256 * 1024 else { throw AgentPluginWire.invalid }
        var ids: Set<String> = [], names: Set<String> = [], tickets: Set<UUID> = []
        for instance in request.instances {
            guard ids.insert(instance.binding.pluginID).inserted, tickets.insert(instance.binding.instanceID).inserted else { throw AgentPluginWire.invalid }
            for tool in try instance.tools() {
                guard let name = tool["name"]?.stringValue, names.insert(name).inserted else { throw AgentPluginWire.invalid }
            }
        }
        if let epoch, epoch != request.epoch {
            // 新应用代次只有旧心跳失效后才可接管，旧代次以后永远不再接纳。
            guard !fresh(), !retired.contains(request.epoch), retired.count < 128 else { throw unavailable }
            retired.insert(epoch); sequence = 0
            failAll()
        }
        guard !retired.contains(request.epoch), request.sequence > sequence else { throw unavailable }
        epoch = request.epoch; sequence = request.sequence; heartbeat = now(); instances = request.instances
        var claims: [AgentPluginClaim] = []
        for id in pending.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard var item = pending[id], item.result == nil else { continue }
            guard now() < item.deadline, try instances.contains(where: { try $0.contains(item.invocation) }) else {
                item.result = .failure(unavailable); pending[id] = item; continue
            }
            if item.claim == nil, claims.count < 4 {
                let claim = UUID(); item.claim = claim; pending[id] = item
                claims.append(AgentPluginClaim(claimID: claim, invocation: item.invocation, expiresUptime: item.deadline))
            }
        }
        return AgentPluginSyncResponse(claims: claims)
    }

    func dispatch(_ invocation: AgentPluginInvocation, taskID: String, approvalSequence: UInt64) async throws -> String {
        try invocation.validate(); try Task.checkCancellation()
        guard !stopLedgerFull, !blockedSessions.contains(invocation.sessionID),
              approvalSequence > (approvalCutoff[taskID] ?? 0),
              fresh(), pending.count < 16, seen.count < 4096, !seen.contains(invocation.requestID),
              try instances.contains(where: { try $0.contains(invocation) }) else { throw unavailable }
        seen.insert(invocation.requestID)
        pending[invocation.requestID] = Pending(invocation: invocation, deadline: now() + 8)
        defer { pending.removeValue(forKey: invocation.requestID) }
        while let item = pending[invocation.requestID] {
            try Task.checkCancellation()
            guard fresh(), now() < item.deadline,
                  try instances.contains(where: { try $0.contains(invocation) }) else { throw unavailable }
            if let result = item.result { return try result.get() }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw unavailable
    }

    func reply(_ request: AgentPluginReplyRequest) throws {
        let id = request.claim.invocation.requestID
        guard fresh(), request.epoch == epoch, var item = pending[id], item.result == nil,
              item.claim == request.claim.claimID, item.invocation == request.claim.invocation,
              item.deadline == request.claim.expiresUptime,
              now() < item.deadline, try instances.contains(where: { try $0.contains(item.invocation) }),
              (request.resultJSON == nil) != (request.failure == nil) else { throw unavailable }
        // 合法领取的第一次回复先消费；坏结果不能修正后重放同一领取。
        pending[id]?.result = .failure(AgentPluginWire.invalid)
        // 先校验来源与封闭结果；坏回复不获成功，已领取请求永不另交一个执行者。
        if let text = request.resultJSON {
            _ = try item.invocation.result(text); item.result = .success(text)
        } else {
            guard let failure = request.failure, failure.utf8.count <= 2048 else { throw AgentPluginWire.invalid }
            item.result = .failure(ApelinError(.unavailable, failure))
        }
        pending[id] = item
    }

    /// 只有宿主接到一条新的合法输入才解除停止栅栏；旧审批截断线从真实任务记录取得。
    func beginInput(sessionID: String, taskID: String, through sequence: UInt64) {
        guard blockedSessions.contains(sessionID) else { return }
        guard approvalCutoff[taskID] != nil || approvalCutoff.count < 1024 else { stopLedgerFull = true; return }
        approvalCutoff[taskID] = max(approvalCutoff[taskID] ?? 0, sequence)
        blockedSessions.remove(sessionID)
    }

    func cancel(sessionID: String) {
        guard blockedSessions.contains(sessionID) || blockedSessions.count < 1024 else { stopLedgerFull = true; failAll(); return }
        blockedSessions.insert(sessionID)
        for id in pending.keys where pending[id]?.invocation.sessionID == sessionID {
            pending[id]?.result = .failure(unavailable)
        }
    }
    private func failAll() { for id in pending.keys { pending[id]?.result = .failure(unavailable) } }
}
