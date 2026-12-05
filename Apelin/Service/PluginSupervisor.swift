import ApelinCore
import ApelinProtocol
import Foundation

/// 只持有不可变原生记录；授权来源是人工管理页，不接受 JS／RPC／Agent 自述授权。
struct InstalledPlugin: @unchecked Sendable {
    let native: APPluginRecord
    var identifier: String { native.identifier }
    var name: String { native.displayName }
    var enabled: Bool { native.isEnabled }
    var version: String { native.manifest["version"] as? String ?? "" }
    var author: String { native.manifest["author"] as? String ?? "" }
    var summary: String {
        let localized = native.manifest["localizedDescriptions"] as? [String: String]
        return localized?["zh-Hans"] ?? localized?["zh-CN"] ?? localized?["zh"] ?? (native.manifest["description"] as? String ?? "")
    }
    var reviewDigest: String { native.reviewDigest }
    var capabilities: [String] { native.requestedCapabilities }
}

struct PluginHostSnapshot: Sendable {
    let identifier: String
    let toolsJSON: String
    let hookEvents: [String]
    let uiJSON: String?
    let panel: PluginPanelSource?
}

struct PluginPanelSource: Sendable {
    let title: String
    let entry: String
    let files: [String: Data]
}

struct PluginHTMLPanelSnapshot: Sendable {
    let binding: AgentPluginBinding
    let title: String
    let entry: String
    let files: [String: Data]
}

struct PluginHostStatus: Sendable {
    let identifier: String
    let phase: String
    let message: String
}

private struct NativePluginHost: @unchecked Sendable {
    // 原生实现串行加锁；唯一的并行入口 revoke 只写原子位。
    let client: APPluginHostClient
    let store: APPluginStore
}

private final class PluginQuotaReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?
    func store(_ data: Data?) { lock.lock(); value = data; lock.unlock() }
    func load() -> Data? { lock.lock(); defer { lock.unlock() }; return value }
}

private struct PluginStoredModelSelection: Decodable {
    let provider: AgentProvider
    let storeID: String?
    let model: String?
}

/// 独立宿主只返回纯数据，不接管后台、通知、桌宠或实时活动，也不完成审批。
/// 失败不按旧启用记录重启；无法回收的实例保留句柄，不能另建一个代替。
/// 三十秒存活和十秒空闲租约保持不变；界面查询不运行 JS、不延长总租约。
actor PluginSupervisor {
    static let shared = PluginSupervisor()
    private enum Phase: Equatable, Sendable { case starting, running, stopping, failed }
    private struct Entry: Sendable {
        let ticket: UUID
        let host: NativePluginHost
        var phase: Phase
        var message = ""
        var snapshot: AgentPluginInstance?
        var ui: PluginUIInstance?
        var panel: PluginHTMLPanelSnapshot?
        var uiBusy = false
    }
    private let io = DispatchQueue(label: "com.xyzl.apelin.plugins", qos: .utility)
    private var entries: [String: Entry] = [:]
    private var attempts: [String: [TimeInterval]] = [:]
    private var monitor: Task<Void, Never>?
    private var maintenance = PluginMaintenanceLedger()
    private var uiGeneration: UInt64 = 0

    private init() {}

    private func perform<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            io.async {
                do { continuation.resume(returning: try autoreleasepool(invoking: body)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// 启动监测本身不会列举／运行插件，也不改变任何授权或目录。
    func startMonitoring() {
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
                await self?.sweep()
            }
        }
    }

    func start(_ record: InstalledPlugin, root: URL = DataFolder.app.root) async throws -> PluginHostSnapshot {
        let identifier = record.identifier
        guard !maintenance.contains(identifier), entries[identifier] == nil, entries.count < 4 else {
            throw failure("该插件仍有运行／停止中的实例，或已达到四个并行宿主的上限。")
        }
        let now = ProcessInfo.processInfo.systemUptime
        let recent = (attempts[identifier] ?? []).filter { now >= $0 && now - $0 < 60 }
        guard recent.count < 3, recent.last.map({ now - $0 >= 5 }) ?? true else {
            throw failure("启动过于频繁：同一插件至少间隔五秒，每分钟最多三次；失败不重置预算。")
        }
        guard attempts[identifier] != nil || attempts.count < 128 else {
            throw failure("本轮插件启动记录已达上限，请重新打开主应用后再试。")
        }
        attempts[identifier] = recent + [now]
        let store = try APPluginStore(dataRoot: root, create: false)
        let host = NativePluginHost(client: APPluginHostClient(store: store, record: record.native), store: store)
        if record.capabilities.contains("quota.refresh") {
            host.client.setQuotaRefreshHandler { options in
                guard let requestData = try? JSONSerialization.data(withJSONObject: options, options: [.sortedKeys]) else { return nil }
                let semaphore = DispatchSemaphore(value: 0)
                let box = PluginQuotaReplyBox()
                let task = Task.detached(priority: .userInitiated) {
                    box.store(await Self.quotaRefreshReply(optionsJSON: requestData))
                    semaphore.signal()
                }
                guard semaphore.wait(timeout: .now() + 12) == .success else {
                    task.cancel()
                    return nil
                }
                guard let bytes = box.load(),
                      let value = try? JSONSerialization.jsonObject(with: bytes) as? [AnyHashable: Any] else { return nil }
                return value
            }
        }
        let ticket = UUID()
        let hasUI = record.capabilities.contains("ui.register")
        let panelDefinition = record.native.manifest["ui"] as? [String: Any]
        let panelEntry = panelDefinition?["entry"] as? String
        let localizedTitles = panelDefinition?["localizedTitles"] as? [String: String]
        let panelTitle = localizedTitles?["zh-Hans"] ?? localizedTitles?["zh-CN"] ?? localizedTitles?["zh"] ??
            (panelDefinition?["title"] as? String) ?? record.name
        entries[identifier] = Entry(ticket: ticket, host: host, phase: .starting)
        do {
            let snapshot = try await withTaskCancellationHandler {
                try await perform {
                    try host.client.start()
                    let panel: PluginPanelSource?
                    if let panelEntry {
                        let files = try host.store.panelFiles(for: record.native)
                        guard files[panelEntry] != nil else {
                            throw PluginUIInstance.invalid
                        }
                        panel = PluginPanelSource(title: panelTitle, entry: panelEntry, files: files)
                    } else {
                        panel = nil
                    }
                    return PluginHostSnapshot(identifier: identifier, toolsJSON: host.client.toolDescriptorsJSON,
                                              hookEvents: host.client.hookEvents,
                                              uiJSON: hasUI ? try host.client.readUISnapshot() : nil,
                                              panel: panel)
                }
            } onCancel: { host.client.revoke() }
            guard !Task.isCancelled, !maintenance.contains(identifier), entries[identifier]?.ticket == ticket, entries[identifier]?.phase == .starting else {
                throw failure("启动期间插件已被撤销，旧启动结果不会恢复实例。")
            }
            let binding = AgentPluginBinding(pluginID: identifier, version: record.version, reviewDigest: record.reviewDigest, instanceID: ticket)
            let hooks = try snapshot.hookEvents.map { event -> AgentPluginHook in
                guard let hook = AgentPluginHook(rawValue: event) else { throw AgentPluginWire.invalid }; return hook
            }
            let offered = AgentPluginInstance(binding: binding, toolsJSON: snapshot.toolsJSON, hooks: hooks)
            _ = try offered.tools()
            entries[identifier]?.snapshot = offered
            if let json = snapshot.uiJSON { entries[identifier]?.ui = try PluginUIInstance(binding: binding, snapshotJSON: json) }
            if let panel = snapshot.panel {
                entries[identifier]?.panel = PluginHTMLPanelSnapshot(binding: binding, title: panel.title, entry: panel.entry, files: panel.files)
            }
            entries[identifier]?.phase = .running
            await publishUI()
            guard entries[identifier]?.ticket == ticket, entries[identifier]?.phase == .running, !maintenance.contains(identifier) else {
                throw failure("界面发布前实例已停止，旧启动结果已丢弃。")
            }
            return snapshot
        } catch {
            host.client.revoke()
            await retire(identifier: identifier, ticket: ticket, host: host, message: error.localizedDescription)
            throw error
        }
    }

    /// 只读内存实例；不扫描授权文件、不启动或恢复任何宿主。
    func runningInstances() -> [AgentPluginInstance] {
        entries.sorted { $0.key < $1.key }.compactMap { identifier, entry in
            !maintenance.contains(identifier) && entry.phase == .running ? entry.snapshot : nil
        }
    }

    func uiInstances() -> [PluginUIInstance] {
        entries.sorted { $0.key < $1.key }.compactMap { identifier, entry in
            guard !maintenance.contains(identifier), entry.phase == .running, let ui = entry.ui,
                  !ui.slots.isEmpty || entry.panel != nil else { return nil }
            return ui
        }
    }

    func htmlPanel(_ binding: AgentPluginBinding) -> PluginHTMLPanelSnapshot? {
        guard !maintenance.contains(binding.pluginID), let entry = entries[binding.pluginID], entry.phase == .running,
              entry.ticket == binding.instanceID, let panel = entry.panel, panel.binding == binding else { return nil }
        return panel
    }

    private func publishUI() async {
        guard uiGeneration < UInt64.max else { return }
        uiGeneration += 1
        let generation = uiGeneration
        let current = uiInstances()
        await PluginUISlotManager.shared.replace(current, generation: generation)
    }

    /// 领取者只可对完全相同的手动运行实例派发，整个 await 前后都复核票据。
    func dispatch(_ invocation: AgentPluginInvocation, expiresUptime: TimeInterval) async throws -> String {
        try invocation.validate()
        guard expiresUptime.isFinite, ProcessInfo.processInfo.systemUptime < expiresUptime else { throw failure("领取已过期，不再执行插件。") }
        let identifier = invocation.binding.pluginID
        guard !maintenance.contains(identifier), let entry = entries[identifier], entry.phase == .running,
              let snapshot = entry.snapshot, try snapshot.contains(invocation) else { throw failure("插件实例已更换或不再运行。") }
        let result = try await request(identifier: identifier) { client in
            guard ProcessInfo.processInfo.systemUptime < expiresUptime else { throw AgentPluginWire.invalid }
            if let hook = invocation.hook { return try client.runHook(hook.rawValue, payloadJSON: invocation.argumentsJSON) }
            return try client.callTool(invocation.member, argumentsJSON: invocation.argumentsJSON)
        }
        guard entries[identifier]?.ticket == invocation.binding.instanceID,
              entries[identifier]?.snapshot?.binding == invocation.binding, !maintenance.contains(identifier) else {
            throw failure("插件结果属于已退役实例，已丢弃。")
        }
        _ = try invocation.result(result)
        return result
    }

    /// 此入口只由本应用原生控件调用；没有 daemon/RPC/Agent 入口，也没有会话参数。
    func invokeUI(_ binding: AgentPluginBinding, revision: UInt64, surface: String, target: String, payloadJSON: String) async throws -> PluginUIActionResult {
        let identifier = binding.pluginID
        guard !maintenance.contains(identifier), let entry = entries[identifier], entry.phase == .running,
              entry.ticket == binding.instanceID, entry.ui?.binding == binding, entry.ui?.revision == revision, !entry.uiBusy else {
            throw failure("该控件已过期、正在处理上一次点击，或不属于当前运行实例。")
        }
        entries[identifier]?.uiBusy = true
        defer { if entries[identifier]?.ticket == entry.ticket { entries[identifier]?.uiBusy = false } }
        do {
            let json = try await request(identifier: identifier, refreshUI: false) {
                try $0.invokeUI(surface, target: target, revision: revision, payloadJSON: payloadJSON)
            }
            let value = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
            guard let rawSnapshot = value?["snapshot"], let rawResponse = value?["response"] else { throw PluginUIInstance.invalid }
            let snapshotText = String(decoding: try JSONSerialization.data(withJSONObject: rawSnapshot), as: UTF8.self)
            let decoded = try PluginUIInstance(binding: binding, snapshotJSON: snapshotText)
            guard entries[identifier]?.ticket == entry.ticket, entries[identifier]?.phase == .running,
                  !maintenance.contains(identifier), let latest = entries[identifier]?.ui,
                  latest.binding == binding, latest.revision <= decoded.revision else { throw PluginUIInstance.invalid }
            if decoded.revision > latest.revision {
                entries[identifier]?.ui = decoded
                await publishUI()
            }
            guard let current = entries[identifier]?.ui, current.binding == binding else { throw PluginUIInstance.invalid }
            let responseText = String(decoding: try JSONSerialization.data(withJSONObject: rawResponse), as: UTF8.self)
            return PluginUIActionResult(instance: current, responseJSON: responseText)
        } catch {
            entry.host.client.revoke()
            await retire(identifier: identifier, ticket: entry.ticket, host: entry.host, message: "界面交互失败，原实例已撤销。")
            throw error
        }
    }

    /// 只把 HTML 面板消息交给本实例启动时注册的同步 JSON handler；不接入 Agent、daemon 或内置工具。
    func invokeUIPanelMessage(_ binding: AgentPluginBinding, method: String, payloadJSON: String) async throws -> String {
        let identifier = binding.pluginID
        guard method.utf8.count > 0, method.utf8.count <= 64, (try? AgentPluginWire.parse(payloadJSON)) != nil,
              !maintenance.contains(identifier), let entry = entries[identifier], entry.phase == .running,
              entry.ticket == binding.instanceID, entry.panel?.binding == binding, !entry.uiBusy else {
            throw failure("面板消息无效、实例已过期，或上一次面板调用仍在处理。")
        }
        entries[identifier]?.uiBusy = true
        defer { if entries[identifier]?.ticket == entry.ticket { entries[identifier]?.uiBusy = false } }
        do {
            let json = try await request(identifier: identifier) {
                try $0.invokeUIPanelMessage(method, payloadJSON: payloadJSON)
            }
            guard let value = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  Set(value.keys) == ["pluginID", "reviewDigest", "result"],
                  value["pluginID"] as? String == binding.pluginID,
                  value["reviewDigest"] as? String == binding.reviewDigest,
                  let result = value["result"] else { throw PluginUIInstance.invalid }
            let bytes = try JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed, .sortedKeys])
            guard bytes.count <= 64 * 1024, entries[identifier]?.ticket == entry.ticket,
                  entries[identifier]?.phase == .running, !maintenance.contains(identifier),
                  entries[identifier]?.panel?.binding == binding else { throw PluginUIInstance.invalid }
            return String(decoding: bytes, as: UTF8.self)
        } catch {
            entry.host.client.revoke()
            await retire(identifier: identifier, ticket: entry.ticket, host: entry.host, message: "面板交互失败，原实例已撤销。")
            throw error
        }
    }

    /// 仅返回有来源的文本结果；不调用内置工具、不发送提示、不批准会话。
    func callTool(plugin identifier: String, name: String, argumentsJSON: String) async throws -> String {
        try await request(identifier: identifier) { try $0.callTool(name, argumentsJSON: argumentsJSON) }
    }
    func runHook(plugin identifier: String, event: String, payloadJSON: String) async throws -> String {
        try await request(identifier: identifier) { try $0.runHook(event, payloadJSON: payloadJSON) }
    }

    private func request(identifier: String, refreshUI: Bool = true, body: @escaping @Sendable (APPluginHostClient) throws -> String) async throws -> String {
        guard !maintenance.contains(identifier), let entry = entries[identifier], entry.phase == .running else { throw failure("插件没有处于可派发状态，或正在维护。") }
        do {
            let result = try await withTaskCancellationHandler {
                try await perform {
                    let text = try body(entry.host.client)
                    let ui = entry.ui != nil ? try entry.host.client.readUISnapshot() : nil
                    return (text, ui)
                }
            } onCancel: { entry.host.client.revoke() }
            guard !Task.isCancelled, !maintenance.contains(identifier), entries[identifier]?.ticket == entry.ticket, entries[identifier]?.phase == .running else {
                throw failure("请求结束前实例已撤销，结果已丢弃。")
            }
            if refreshUI, let json = result.1, let binding = entry.ui?.binding {
                let next = try PluginUIInstance(binding: binding, snapshotJSON: json)
                if next.revision >= (entries[identifier]?.ui?.revision ?? 0) { entries[identifier]?.ui = next }
                await publishUI()
            }
            guard !Task.isCancelled, !maintenance.contains(identifier), entries[identifier]?.ticket == entry.ticket, entries[identifier]?.phase == .running else {
                throw failure("发布期间实例已退役，旧结果已丢弃。")
            }
            return result.0
        } catch {
            entry.host.client.revoke()
            await retire(identifier: identifier, ticket: entry.ticket, host: entry.host, message: error.localizedDescription)
            throw error
        }
    }

    /// 保持维护租约跨越撤销、回收、提交及回读；任一失败都不自动重启。
    func withStoppedPlugin<Value: Sendable>(_ identifier: String, mutation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        guard let ticket = maintenance.begin(identifier) else { throw failure("该插件正在维护，请等待本次操作回读结束。") }
        defer { maintenance.finish(identifier, ticket: ticket) }
        await publishUI()
        try await stop(identifier)
        try Task.checkCancellation()
        return try await mutation()
    }

    /// 停止成功只说明宿主已回收；授权是否撤销由独立存储事务回读确认。
    func stop(_ identifier: String) async throws {
        guard let entry = entries[identifier] else { return }
        entry.host.client.revoke()
        entries[identifier]?.phase = .stopping
        entries[identifier]?.ui = nil
        await publishUI()
        do {
            try await stopNative(entry.host)
            if entries[identifier]?.ticket == entry.ticket { entries.removeValue(forKey: identifier) }
            await publishUI()
        } catch {
            if entries[identifier]?.ticket == entry.ticket {
                entries[identifier]?.phase = .failed
                entries[identifier]?.message = "未能确认原实例已回收，保留句柄；需手工重试停止。"
            }
            await publishUI()
            throw error
        }
    }

    private func stopNative(_ host: NativePluginHost) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            io.async {
                do { try autoreleasepool { try host.client.stop() }; continuation.resume() }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
    private func retire(identifier: String, ticket: UUID, host: NativePluginHost, message: String) async {
        if entries[identifier]?.ticket == ticket {
            entries[identifier]?.phase = .stopping
            entries[identifier]?.ui = nil
        }
        await publishUI()
        do {
            try await stopNative(host)
            if entries[identifier]?.ticket == ticket { entries.removeValue(forKey: identifier) }
        } catch {
            if entries[identifier]?.ticket == ticket {
                entries[identifier]?.phase = .failed
                entries[identifier]?.message = message + " 原实例回收尚未确认，请手工重试停止。"
            }
        }
        await publishUI()
    }

    /// 前台恢复先复核资源与授权，再允许旧界面重新可见；不启动或重启实例。
    func refreshUI() async {
        await sweep()
        await publishUI()
    }

    private func sweep() async {
        for (identifier, entry) in entries where entry.phase == .running {
            do {
                let json = try await perform {
                    try entry.host.client.validateRunning()
                    return entry.ui != nil ? try entry.host.client.readUISnapshot() : nil
                }
                guard entries[identifier]?.ticket == entry.ticket, entries[identifier]?.phase == .running,
                      !maintenance.contains(identifier) else { continue }
                if let json, let binding = entry.ui?.binding {
                    let next = try PluginUIInstance(binding: binding, snapshotJSON: json)
                    if next.revision >= (entries[identifier]?.ui?.revision ?? 0), next != entries[identifier]?.ui {
                        entries[identifier]?.ui = next
                        await publishUI()
                    }
                }
            } catch {
                entry.host.client.revoke()
                await retire(identifier: identifier, ticket: entry.ticket, host: entry.host, message: error.localizedDescription)
            }
        }
    }

    func status() -> [PluginHostStatus] {
        entries.sorted { $0.key < $1.key }.map { identifier, entry in
            let phase: String
            switch entry.phase {
            case .starting: phase = "正在启动"
            case .running: phase = "运行中"
            case .stopping: phase = "正在停止"
            case .failed: phase = "等待回收"
            }
            return PluginHostStatus(identifier: identifier, phase: phase, message: entry.message)
        }
    }
    nonisolated private static func quotaRefreshReply(optionsJSON: Data) async -> Data? {
        func encode(_ object: [String: Any]) -> Data? {
            try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed])
        }
        func failed(_ message: String) -> Data? {
            encode(["ok": false, "outcome": AgentQuotaFetchOutcome.failed.rawValue,
                    "updated": false, "rateLimited": false, "error": message])
        }
        guard let options = (try? JSONSerialization.jsonObject(with: optionsJSON)) as? [String: Any],
              Set(options.keys).isSubset(of: ["provider", "accountID", "storeID", "chatID"]),
              options.values.allSatisfy({ $0 is String }) else { return failed("额度请求选项无效。") }

        let defaults = UserDefaults.standard
        guard let selectedChatID = defaults.string(forKey: "chat.selectedID").flatMap(UUID.init(uuidString:)) else {
            return failed("请先选择要刷新额度的聊天。")
        }
        let scopedKey = "composer.modelSelection.conversation.\(selectedChatID.uuidString)"
        let selectionData = defaults.data(forKey: scopedKey) ?? defaults.data(forKey: "composer.modelSelection")
        guard let selectionData,
              let selection = try? JSONDecoder().decode(PluginStoredModelSelection.self, from: selectionData) else {
            return failed("当前聊天没有已选择的服务商账号。")
        }
        if let chatID = options["chatID"] as? String,
           UUID(uuidString: chatID) != selectedChatID { return failed("额度请求不属于当前选中的聊天。") }
        if let provider = options["provider"] as? String,
           provider != selection.provider.rawValue { return failed("额度请求服务商必须与当前聊天一致。") }
        let requestedAccount = (options["accountID"] as? String) ?? (options["storeID"] as? String)
        let accountID = selection.storeID ?? selection.provider.rawValue
        if let requestedAccount, requestedAccount != accountID {
            return failed("额度请求账号必须与当前聊天一致。")
        }
        if let first = options["accountID"] as? String, let second = options["storeID"] as? String, first != second {
            return failed("额度请求账号标识不一致。")
        }

        do {
            let response = try await ApelinService.app.agentProviderQuota(
                provider: selection.provider, mode: .manualRefresh, foreground: true,
                force: false, accountID: accountID,
            )
            guard !Task.isCancelled, response.quotas.count == 1, let snapshot = response.quotas.first,
                  snapshot.provider == selection.provider,
                  defaults.string(forKey: "chat.selectedID").flatMap(UUID.init(uuidString:)) == selectedChatID,
                  (defaults.data(forKey: scopedKey) ?? defaults.data(forKey: "composer.modelSelection")) == selectionData
            else { return failed("聊天账号已切换或没有匹配的额度快照。") }
            let outcome = snapshot.outcome ?? .cached
            let updated = outcome == .updated
            var result: [String: Any] = [
                "ok": updated,
                "outcome": outcome.rawValue,
                "updated": updated,
                "rateLimited": outcome == .rateLimited,
                "status": snapshot.status.rawValue,
            ]
            var safeSnapshot: [String: Any] = [
                "provider": snapshot.provider.rawValue,
                "kind": snapshot.kind.rawValue,
                "source": snapshot.source.rawValue,
                "status": snapshot.status.rawValue,
            ]
            if let value = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot.balances)) { safeSnapshot["balances"] = value }
            if let packages = snapshot.creditPackages,
               let value = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(packages)) { safeSnapshot["creditPackages"] = value }
            if let value = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot.windows)) { safeSnapshot["windows"] = value }
            if let value = snapshot.planName { safeSnapshot["planName"] = value }
            if let value = snapshot.relayKind { safeSnapshot["relayKind"] = value }
            if let value = snapshot.updatedAt { safeSnapshot["updatedAt"] = value.timeIntervalSince1970 }
            if let value = snapshot.nextAllowedAt { safeSnapshot["nextAllowedAt"] = value.timeIntervalSince1970 }
            if let value = snapshot.manualDebounceUntil { safeSnapshot["manualDebounceUntil"] = value.timeIntervalSince1970 }
            if let value = snapshot.cooldownUntil { safeSnapshot["cooldownUntil"] = value.timeIntervalSince1970 }
            if let value = snapshot.circuitBrokenUntil { safeSnapshot["circuitBrokenUntil"] = value.timeIntervalSince1970 }
            result["snapshot"] = safeSnapshot
            if outcome == .rateLimited {
                let now = Date()
                let retry = [snapshot.manualDebounceUntil, snapshot.nextAllowedAt, snapshot.cooldownUntil, snapshot.circuitBrokenUntil]
                    .compactMap { $0 }.filter { $0 > now }.max()
                if let retry { result["retryAfterSeconds"] = max(1, Int(ceil(retry.timeIntervalSince(now)))) }
                result["error"] = "额度刷新受限，请在允许时间后重试。"
            } else if outcome == .unsupported {
                result["error"] = "当前服务商不支持实时额度查询。"
            } else if outcome == .cached {
                result["error"] = "返回的是缓存额度，没有执行新的查询。"
            } else if outcome == .failed {
                result["error"] = "额度查询失败，保留上次有效数据。"
            }
            return encode(result)
        } catch {
            return failed("额度查询暂时不可用；未向插件返回凭据或原始响应。")
        }
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "com.xyzl.apelin.plugin-supervisor", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
