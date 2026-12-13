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
    private var bubble: AgentPluginPetBubble?
    private var applicationSource: ChannelApplicationPeer?
    private var petActions: [AgentPluginPetAction] = []
    private struct PetPending {
        let claim: AgentPluginPetClaim
        var claimed = false
        var confirmed: Bool?
    }
    private var petPending: [UUID: PetPending] = [:]
    // ID只消费一次；预算耗尽即拒绝，不驱逐旧ID后允许重放。
    private var seenPetActions: Set<UUID> = []
    // 有界一次性事件账本；撤销、实例移除、失联或换epoch后不能重放旧事件续命。
    private var seenBubbles: Set<UUID> = []
    private var pending: [UUID: Pending] = [:]
    private var seen: Set<UUID> = []
    private var activeTasks: [String: String] = [:]
    private var blockedSessions: Set<String> = []
    private var approvalCutoff: [String: UInt64] = [:]
    private var stopLedgerFull = false
    private let now: @Sendable () -> TimeInterval
    init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { self.now = now }
    private var unavailable: ApelinError { ApelinError(.unavailable, "插件桥未连接、实例已撤销或请求已过期；不会自动重放。") }

    private func fresh() -> Bool { let age = now() - heartbeat; return age >= 0 && age < 3 }
    func catalog() -> [AgentPluginInstance] { fresh() ? instances : [] }

    func petBubble() -> (event: AgentPluginPetBubble, leaseExpiresUptime: TimeInterval)? {
        guard fresh(), let bubble, now() < bubble.expiresUptime,
              instances.contains(where: { $0.binding == bubble.binding }) else { return nil }
        return (bubble, min(bubble.expiresUptime, heartbeat + 3))
    }

    func petActionCatalog() -> [AgentPluginPetAction] { fresh() && applicationSource != nil ? petActions : [] }

    /// 只能由HUD监督器消费其已验证的一次性票据后调用，不接受HUD传来的成员或binding。
    func dispatchPetAction(_ action: AgentPluginPetAction, actionID: UUID) async throws {
        try action.validate(); try Task.checkCancellation()
        guard fresh(), applicationSource != nil, petActions.contains(action),
              petPending.count < 8, seenPetActions.count < 4096, !seenPetActions.contains(actionID) else { throw unavailable }
        seenPetActions.insert(actionID)
        let claim = AgentPluginPetClaim(claimID: UUID(), action: action, expiresUptime: now() + 6)
        petPending[actionID] = PetPending(claim: claim)
        defer { petPending.removeValue(forKey: actionID) }
        while let item = petPending[actionID] {
            try Task.checkCancellation()
            guard fresh(), now() < item.claim.expiresUptime, petActions.contains(action) else { throw unavailable }
            if let confirmed = item.confirmed {
                guard confirmed else { throw unavailable }; return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw unavailable
    }

    func sync(_ request: AgentPluginSyncRequest, source: ChannelApplicationPeer? = nil) throws -> AgentPluginSyncResponse {
        guard request.instances.count <= 4, request.sequence > 0,
              try JSONCoding.encode(request.instances).count <= 256 * 1024 else { throw AgentPluginWire.invalid }
        var ids: Set<String> = [], names: Set<String> = [], tickets: Set<UUID> = []
        for instance in request.instances {
            guard ids.insert(instance.binding.pluginID).inserted, tickets.insert(instance.binding.instanceID).inserted else { throw AgentPluginWire.invalid }
            for tool in try instance.tools() {
                guard let name = tool["name"]?.stringValue, names.insert(name).inserted else { throw AgentPluginWire.invalid }
            }
        }
        let actions = request.petActions ?? [], receipts = request.petReceipts ?? []
        guard actions.count <= 4, receipts.count <= 8,
              (actions.isEmpty && receipts.isEmpty) || source != nil else { throw unavailable }
        var actionKeys: Set<String> = []
        for action in actions {
            try action.validate()
            guard request.instances.contains(where: { $0.binding == action.binding }),
                  actionKeys.insert(action.binding.pluginID + "/" + action.identifier).inserted else { throw AgentPluginWire.invalid }
        }
        if let applicationSource {
            // 同epoch不允许另一内核应用代次接管；新epoch也必须等旧租约失效。
            guard source == applicationSource || (request.epoch != epoch && !fresh() && source != nil) else { throw unavailable }
        }
        let instant = now()
        if let incoming = request.petBubble {
            try incoming.validate()
            guard instant.isFinite, instant >= 0, incoming.expiresUptime > instant,
                  incoming.expiresUptime <= instant + incoming.duration,
                  request.instances.contains(where: { $0.binding == incoming.binding }) else { throw AgentPluginWire.invalid }
            if fresh(), request.epoch == epoch, incoming.id == bubble?.id {
                guard incoming == bubble else { throw unavailable }
            } else {
                guard !seenBubbles.contains(incoming.id), seenBubbles.count < 4096 else { throw unavailable }
            }
        }
        var receiptIDs: Set<UUID> = []
        for receipt in receipts {
            guard fresh(), request.epoch == epoch, source == applicationSource,
                  receiptIDs.insert(receipt.claim.claimID).inserted,
                  petPending.values.contains(where: {
                      $0.claim == receipt.claim && $0.claimed && $0.confirmed == nil &&
                          instant < $0.claim.expiresUptime && actions.contains($0.claim.action)
                  }) else { throw unavailable }
        }
        if let epoch, epoch != request.epoch {
            // 新应用代次只有旧心跳失效后才可接管，旧代次以后永远不再接纳。
            guard !fresh(), !retired.contains(request.epoch), retired.count < 128 else { throw unavailable }
            retired.insert(epoch); sequence = 0
            failAll()
        }
        guard !retired.contains(request.epoch), request.sequence > sequence else { throw unavailable }
        epoch = request.epoch; sequence = request.sequence; heartbeat = instant; instances = request.instances
        applicationSource = source
        petActions = actions
        for receipt in receipts {
            if let id = petPending.first(where: { $0.value.claim == receipt.claim })?.key {
                petPending[id]?.confirmed = receipt.confirmed
            }
        }
        var petClaims: [AgentPluginPetClaim] = []
        for id in petPending.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard var item = petPending[id], item.confirmed == nil else { continue }
            guard instant < item.claim.expiresUptime, actions.contains(item.claim.action) else {
                item.confirmed = false; petPending[id] = item; continue
            }
            if !item.claimed, petClaims.count < 4 {
                item.claimed = true; petPending[id] = item; petClaims.append(item.claim)
            }
        }
        bubble = request.petBubble
        if let bubble { seenBubbles.insert(bubble.id) }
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
        let liveClaimIDs = pending.values.compactMap { item -> UUID? in
            guard item.result == nil, now() < item.deadline, !blockedSessions.contains(item.invocation.sessionID) else { return nil }
            return item.claim
        }.sorted { $0.uuidString < $1.uuidString }
        return AgentPluginSyncResponse(claims: claims, petClaims: petClaims, liveClaimIDs: liveClaimIDs)
    }

    func dispatch(_ invocation: AgentPluginInvocation, taskID: String, approvalSequence: UInt64) async throws -> String {
        try invocation.validate(); try Task.checkCancellation()
        guard activeTasks[invocation.sessionID] == taskID,
              !stopLedgerFull, !blockedSessions.contains(invocation.sessionID),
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

    func reply(_ request: AgentPluginReplyRequest, source: ChannelApplicationPeer? = nil) throws {
        guard source == applicationSource else { throw unavailable }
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

    /// 同一会话的登记由 AgentOpenTurns 串行执行。换代和撤销在邮箱内一次完成，
    /// 保留停止标记，直到新任务真的收到输入。
    func register(sessionID: String, taskID: String) {
        guard activeTasks[sessionID] != taskID else { return }
        guard activeTasks[sessionID] != nil || activeTasks.count < 1024 else { return }
        revokePending(sessionID: sessionID)
        activeTasks[sessionID] = taskID
    }

    func ended(sessionID: String, taskID: String) {
        guard activeTasks[sessionID] == taskID else { return }
        activeTasks[sessionID] = nil
        revokePending(sessionID: sessionID)
    }

    /// 只有宿主接到一条新的合法输入才解除停止栅栏；旧审批截断线从真实任务记录取得。
    func beginInput(sessionID: String, taskID: String, through sequence: UInt64) {
        guard activeTasks[sessionID] == taskID, blockedSessions.contains(sessionID) else { return }
        guard approvalCutoff[taskID] != nil || approvalCutoff.count < 1024 else { stopLedgerFull = true; return }
        approvalCutoff[taskID] = max(approvalCutoff[taskID] ?? 0, sequence)
        blockedSessions.remove(sessionID)
    }

    func cancel(sessionID: String, taskID: String) {
        guard activeTasks[sessionID] == taskID else { return }
        guard blockedSessions.contains(sessionID) || blockedSessions.count < 1024 else { stopLedgerFull = true; failAll(); return }
        blockedSessions.insert(sessionID)
        revokePending(sessionID: sessionID)
    }

    private func revokePending(sessionID: String) {
        for id in pending.keys where pending[id]?.invocation.sessionID == sessionID {
            pending[id]?.result = .failure(unavailable)
        }
    }
    private func failAll() {
        for id in pending.keys { pending[id]?.result = .failure(unavailable) }
        for id in petPending.keys { petPending[id]?.confirmed = false }
    }
}
