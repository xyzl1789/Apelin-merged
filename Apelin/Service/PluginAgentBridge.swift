import ApelinProtocol
import Foundation

/// 主应用只是领取者：不从日志恢复派发，不调用批准／作答／停止会话，不创建插件宿主。
actor PluginAgentBridge {
    static let shared = PluginAgentBridge()
    private let epoch = UUID()
    private var sequence: UInt64 = 0
    private var loop: Task<Void, Never>?
    private var announced = false
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var petJobs: [UUID: Task<Void, Never>] = [:]
    private var petReceipts: [AgentPluginPetReceipt] = []
    private var seenPetClaims: Set<UUID> = []
    private var petBubble: AgentPluginPetBubble?
    private var petRevision: UInt64 = 0
    private var pendingPetBinding: AgentPluginBinding?
    private var publishedBubbleID: UUID?
    private var synchronization: (id: UUID, task: Task<Bool, Never>)?
    private var hostOffers: [AgentPluginBinding: PluginAgentHostOffer] = [:]
    private var jobBindings: [UUID: AgentPluginBinding] = [:]
    private var petJobBindings: [UUID: AgentPluginBinding] = [:]
    private var seenClaims: Set<UUID> = []
    private struct RunningSnapshot {
        var instances: [AgentPluginInstance]
        var offers: [AgentPluginBinding: PluginAgentHostOffer]
        var actions: [AgentPluginPetAction]
    }
    private init() {}

    /// 旧运行实例不迁移、不被同 ID 新插件覆盖；新来源只读独立宿主，不启动或回退执行。
    private func runningSnapshot() async -> RunningSnapshot {
        let legacy = await PluginSupervisor.shared.runningInstances()
        let legacyIDs = Set(legacy.map { $0.binding.pluginID })
        var offers: [AgentPluginBinding: PluginAgentHostOffer] = [:]
        if let catalog = try? await PluginHostClient.shared.agentHostCatalog() {
            var ids = legacyIDs
            for entry in catalog {
                guard !ids.contains(entry.binding.pluginID), let offer = try? PluginAgentHostOffer(entry) else { continue }
                ids.insert(entry.binding.pluginID)
                offers[offer.instance.binding] = offer
            }
        }
        // 不截取目录后把另一批插件静默代换成已批准实例；原四实例预算仍为硬门禁。
        if legacy.count + offers.count > 4 { offers.removeAll() }
        let ordered = offers.values.sorted { $0.instance.binding.pluginID < $1.instance.binding.pluginID }
        let instances = legacy + ordered.map(\.instance)
        var actions: [AgentPluginPetAction] = []
        for item in await PluginSupervisor.shared.petActions() {
            let action = AgentPluginPetAction(binding: item.binding, identifier: item.identifier, title: item.title)
            if instances.contains(where: { $0.binding == item.binding }), (try? action.validate()) != nil { actions.append(action) }
        }
        actions.append(contentsOf: ordered.flatMap(\.petActions))
        if actions.count > 4 { actions.removeAll() }
        return RunningSnapshot(instances: instances, offers: offers, actions: actions)
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                _ = await self?.poll()
                do { try await Task.sleep(for: .milliseconds(300)) } catch { break }
            }
        }
    }

    /// 只允许父侧宿主用捕获的当前记录绑定调用。JS只能提供text/duration，不能提供binding。
    /// pet.actions必须由父侧按原人工审核快照验证；本端再核对当前实例/版本/审核摘要与认证租约。
    /// 纯气泡不要求UIKit的native总开关或独立grant，也不产生任何HUD控制命令。
    func publishPetBubble(binding: AgentPluginBinding, text: String, duration: Double) async throws {
        guard petRevision < UInt64.max else { throw AgentPluginWire.invalid }
        petRevision += 1
        let revision = petRevision
        pendingPetBinding = binding
        defer { if petRevision == revision { pendingPetBinding = nil } }
        let instances = await runningSnapshot().instances
        try Task.checkCancellation()
        guard revision == petRevision, instances.contains(where: { $0.binding == binding }) else { throw AgentPluginWire.invalid }
        let now = ProcessInfo.processInfo.systemUptime
        let event = AgentPluginPetBubble(binding: binding, text: text, duration: duration, expiresUptime: now + duration)
        try event.validate()
        petBubble = event
        start()
        // 共享在途sync，之后至多补发一次最新快照，不并行产生乱序的发布请求。
        for _ in 0 ..< 2 {
            _ = await poll()
            if publishedBubbleID == event.id, petBubble?.id == event.id { return }
            guard petRevision == revision, petBubble?.id == event.id else { break }
        }
        if petBubble?.id == event.id {
            petBubble = nil
            if petRevision < UInt64.max { petRevision += 1 }
        }
        throw AgentPluginWire.invalid
    }

    /// 停用/卸载/撤权先传原绑定；旧实例的迟到撤销不能清除同ID新实例的气泡。
    func revokePetBubble(binding: AgentPluginBinding) async {
        let pendingMatches = pendingPetBinding == binding
        guard petBubble?.binding == binding || pendingMatches else { return }
        if petBubble?.binding == binding { petBubble = nil; publishedBubbleID = nil }
        if pendingMatches { pendingPetBinding = nil }
        if (pendingMatches || pendingPetBinding == nil), petRevision < UInt64.max { petRevision += 1 }
        // 第一次可能只等到撤销之前已在途的快照，第二次确保发送最新nil/新实例而非返回旧成功。
        for _ in 0 ..< 2 { _ = await poll() }
    }

    private func poll() async -> Bool {
        let current: (id: UUID, task: Task<Bool, Never>)
        if let synchronization { current = synchronization }
        else {
            let id = UUID()
            let task = Task { [weak self] in await self?.sendSnapshot() ?? false }
            current = (id, task); synchronization = current
        }
        let result = await current.task.value
        if synchronization?.id == current.id { synchronization = nil }
        return result
    }

    private func sendSnapshot() async -> Bool {
        let snapshot = await runningSnapshot()
        let instances = snapshot.instances
        hostOffers = snapshot.offers
        for (id, binding) in jobBindings where !instances.contains(where: { $0.binding == binding }) { jobs[id]?.cancel() }
        for (id, binding) in petJobBindings where !instances.contains(where: { $0.binding == binding }) { petJobs[id]?.cancel() }
        let now = ProcessInfo.processInfo.systemUptime
        if let event = petBubble, now >= event.expiresUptime || !instances.contains(where: { $0.binding == event.binding }) {
            petBubble = nil; publishedBubbleID = nil
            if petRevision < UInt64.max { petRevision += 1 }
        }
        // 没有手动运行实例就不连接宿主；撤销旧快照只发一次空快照。
        guard !instances.isEmpty || announced || !jobs.isEmpty || !petJobs.isEmpty || !petReceipts.isEmpty || petBubble != nil,
              sequence < UInt64.max else { return false }
        let actions = snapshot.actions
        let receipts = petReceipts
        petReceipts.removeAll() // 一次性回传；失联后未知，不能重执行或回放旧回执。
        let event = petBubble
        sequence += 1
        do {
            let response = try await ApelinService.app.agentPluginSync(.init(epoch: epoch, sequence: sequence,
                instances: instances, petBubble: event, petActions: actions, petReceipts: receipts))
            let liveClaims = response.liveClaimIDs.map { Set($0) }
            guard response.liveClaimIDs.map({ $0.count <= 16 && Set($0).count == $0.count }) ?? true else { throw AgentPluginWire.invalid }
            for (id, binding) in jobBindings {
                if let liveClaims {
                    if !liveClaims.contains(id) { jobs[id]?.cancel() }
                } else if binding.source == .jsHost {
                    jobs[id]?.cancel()
                }
            }
            announced = !instances.isEmpty
            // 在途结果不能恢复后来撤销或替换的事件。
            if petBubble == event { publishedBubbleID = event?.id }
            for claim in response.claims {
                guard jobs.count < 16, jobs[claim.claimID] == nil, seenClaims.count < 4096,
                      claim.expiresUptime.isFinite, claim.expiresUptime > ProcessInfo.processInfo.systemUptime,
                      claim.expiresUptime <= ProcessInfo.processInfo.systemUptime + 8,
                      (claim.invocation.binding.source == nil || liveClaims?.contains(claim.claimID) == true),
                      instances.contains(where: { (try? $0.contains(claim.invocation)) == true }),
                      seenClaims.insert(claim.claimID).inserted else { continue }
                let offer = snapshot.offers[claim.invocation.binding]
                jobBindings[claim.claimID] = claim.invocation.binding
                jobs[claim.claimID] = Task { [weak self] in
                    guard let self else { return }; await self.execute(claim, hostOffer: offer)
                }
            }
            for claim in (response.petClaims ?? []).prefix(4) {
                guard petJobs.count < 8, seenPetClaims.count < 4096, actions.contains(claim.action),
                      claim.expiresUptime.isFinite, claim.expiresUptime > ProcessInfo.processInfo.systemUptime,
                      claim.expiresUptime <= ProcessInfo.processInfo.systemUptime + 6,
                      seenPetClaims.insert(claim.claimID).inserted else { continue }
                let offer = snapshot.offers[claim.action.binding]
                petJobBindings[claim.claimID] = claim.action.binding
                petJobs[claim.claimID] = Task { [weak self] in
                    guard let self else { return }; await self.executePetAction(claim, hostOffer: offer)
                }
            }
            return true
        } catch {
            for task in jobs.values { task.cancel() }
            for task in petJobs.values { task.cancel() }
            hostOffers.removeAll()
            // 同事件绝不在恢复连接后重放；后台三秒租约也会主动撤下旧展示。
            if petBubble?.id == event?.id {
                petBubble = nil; publishedBubbleID = nil
                if petRevision < UInt64.max { petRevision += 1 }
            }
            if instances.isEmpty, jobs.isEmpty { announced = false }
            return false
        }
    }

    private func executePetAction(_ claim: AgentPluginPetClaim, hostOffer: PluginAgentHostOffer?) async {
        defer { petJobs.removeValue(forKey: claim.claimID); petJobBindings.removeValue(forKey: claim.claimID) }
        var confirmed = false
        do {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < claim.expiresUptime else { throw AgentPluginWire.invalid }
            let text: String?
            if let hostOffer {
                guard claim.action.binding.source == .jsHost, hostOffers[claim.action.binding]?.entry == hostOffer.entry,
                      hostOffer.petActions.contains(claim.action) else { throw AgentPluginWire.invalid }
                let request = PluginAgentHostDispatchRequest(invocationID: claim.claimID, binding: hostOffer.entry.binding,
                    kind: .petAction, member: claim.action.identifier, arguments: .object([:]), expiresUptime: claim.expiresUptime)
                let outcome = try await PluginHostClient.shared.dispatchAgentHost(request)
                guard hostOffers[claim.action.binding]?.entry == hostOffer.entry else { throw AgentPluginWire.invalid }
                text = outcome.petText
            } else {
                guard claim.action.binding.source == nil,
                      await PluginSupervisor.shared.petActions().contains(where: {
                          $0.binding == claim.action.binding && $0.identifier == claim.action.identifier && $0.title == claim.action.title
                      }) else { throw AgentPluginWire.invalid }
                text = try await PluginSupervisor.shared.invokePetAction(claim.action.binding, identifier: claim.action.identifier)
            }
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < claim.expiresUptime else { throw AgentPluginWire.invalid }
            // 有文案时必须经过原认证气泡链；超出信封明确失败，不截断也不伪报已经显示。
            if let text, !text.isEmpty { try await publishPetBubble(binding: claim.action.binding, text: text, duration: 4) }
            confirmed = true
        } catch { /* 仅回传未确认，不重执行；不把异常正文送给HUD。 */ }
        if petReceipts.count < 8, ProcessInfo.processInfo.systemUptime < claim.expiresUptime {
            petReceipts.append(AgentPluginPetReceipt(claim: claim, confirmed: confirmed))
        }
    }

    private func execute(_ claim: AgentPluginClaim, hostOffer: PluginAgentHostOffer?) async {
        defer { jobs.removeValue(forKey: claim.claimID); jobBindings.removeValue(forKey: claim.claimID) }
        let response: AgentPluginReplyRequest
        do {
            try Task.checkCancellation()
            let result: String
            if let hostOffer {
                guard claim.invocation.binding.source == .jsHost,
                      hostOffers[claim.invocation.binding]?.entry == hostOffer.entry else { throw AgentPluginWire.invalid }
                let request = try hostOffer.dispatchRequest(claim.invocation, expiresUptime: claim.expiresUptime)
                let outcome = try await PluginHostClient.shared.dispatchAgentHost(request)
                try Task.checkCancellation()
                guard hostOffers[claim.invocation.binding]?.entry == hostOffer.entry else { throw AgentPluginWire.invalid }
                result = try hostOffer.result(outcome, invocation: claim.invocation)
            } else {
                guard claim.invocation.binding.source == nil else { throw AgentPluginWire.invalid }
                result = try await PluginSupervisor.shared.dispatch(claim.invocation, expiresUptime: claim.expiresUptime)
            }
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < claim.expiresUptime else { throw AgentPluginWire.invalid }
            response = .init(epoch: epoch, claim: claim, resultJSON: result, failure: nil)
        } catch {
            // 失败正文有固定上限，不把底层路径／环境回送插件或模型。
            response = .init(epoch: epoch, claim: claim, resultJSON: nil, failure: "插件执行失败、已撤销或隔离证据不可用；不会自动重试。")
        }
        do { _ = try await ApelinService.app.agentPluginReply(response) }
        catch { /* 一次性回传失败保持未知，不重执行，也不重投递。 */ }
    }
}
