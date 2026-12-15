import Darwin
import Foundation
import ApelinCore
import ApelinProtocol

enum PluginHostMode: String, Sendable {
    case standaloneDaemon
    case inProcessFallback
    case idle
    case unconfirmed
}

/// 应用只连接本次安装的独立宿主。认证失败、超时或回包无效时，不能另起本地实例。
final class PluginHostClient: @unchecked Sendable {
    static let shared = PluginHostClient()

    // 探活用它区分 socket 不存在与响应异常；普通 RPC 的失败回退遵循上游行为。
    private enum TransportFailure: Error { case notConnected }

    private let socketPath: String
    private var hasRunnableEnabledPlugins: Bool {
        PluginRuntimeEngine.shared.hasRunnableEnabledPlugins
    }


    init(uid: UInt32 = geteuid()) {
        self.socketPath = PluginPaths.socketPath(
            home: RoothideRoot.mobileHome(for: Bundle.main.bundlePath),
            uid: uid
        )
    }

    /// 不启动或回退到主应用；目录和执行必须来自同一个独立宿主身份。
    func agentHostCatalog() async throws -> [PluginAgentHostCatalogEntry] {
        try await callSocket(method: PluginAgentHostRPC.catalog, params: nil)
    }

    func dispatchAgentHost(_ invocation: PluginAgentHostDispatchRequest) async throws -> PluginAgentHostDispatchResponse {
        try invocation.validate(now: ProcessInfo.processInfo.systemUptime)
        let params = try JSONCoding.decode(JSONValue.self, from: JSONCoding.encode(invocation))
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let response: PluginAgentHostDispatchResponse = try await callSocket(method: PluginAgentHostRPC.dispatch, params: params)
            try Task.checkCancellation()
            try response.validate(for: invocation, now: ProcessInfo.processInfo.systemUptime)
            return response
        } onCancel: { [weak self] in
            Task {
                _ = try? await self?.callSocketRaw(method: PluginAgentHostRPC.cancel,
                    params: .object(["invocationID": .string(invocation.invocationID.uuidString)]))
            }
        }
    }

    func currentMode() async -> PluginHostMode {
        // 旧宿主可能仍占着锁但已不再响应；先请求监督器清理一次。
        if await probeHost() != .standaloneDaemon {
            _ = try? await ApelinService.app.pluginHostEnsure(forceStart: false)
        }
        return await resolveMode(forceStart: false)
    }

    func ensureHostStarted(forceStart: Bool = false) async {
        let initial = await probeHost()
        if initial == .standaloneDaemon { return }
        let status = try? await ApelinService.app.pluginHostEnsure(forceStart: forceStart)
        if status?.running == true {
            if await waitForStandaloneHost() { return }
        }
        if forceStart || hasRunnableEnabledPlugins {
            PluginRuntimeEngine.shared.startIfNeeded()
        }
    }

    private func resolveMode(forceStart: Bool) async -> PluginHostMode {
        let initial = await probeHost()
        if initial == .standaloneDaemon { return initial }
        let needed = forceStart || hasRunnableEnabledPlugins
        let status = try? await ApelinService.app.pluginHostEnsure(forceStart: forceStart)
        if status?.running == true {
            if await waitForStandaloneHost() { return .standaloneDaemon }
        }
        guard needed else { return .idle }
        PluginRuntimeEngine.shared.startIfNeeded()
        return .inProcessFallback
    }

    func listSummaries() async -> [PluginSummary] {
        if let summaries: [PluginSummary] = try? await callSocket(method: "listPlugins", params: nil) {
            return PluginStore.shared.reconciledSummaries(summaries)
        }
        await ensureHostStarted(forceStart: false)
        if let summaries: [PluginSummary] = try? await callSocket(method: "listPlugins", params: nil) {
            return PluginStore.shared.reconciledSummaries(summaries)
        }
        PluginRuntimeEngine.shared.startIfNeeded()
        return PluginStore.shared.reconciledSummaries(PluginRuntimeEngine.shared.listSummaries())
    }

    func reloadAll() async -> [PluginSummary] {
        await ensureHostStarted(forceStart: true)
        if let summaries: [PluginSummary] = try? await callSocket(method: "reloadAll", params: nil) {
            return summaries
        }
        PluginRuntimeEngine.shared.reloadAll()
        return PluginRuntimeEngine.shared.listSummaries()
    }

    func reload(pluginID: String) async throws -> PluginSummary {
        await ensureHostStarted(forceStart: false)
        if let summary: PluginSummary = try? await callSocket(
            method: "reloadPlugin",
            params: .object(["pluginID": .string(pluginID)])
        ) {
            return summary
        }
        return try PluginRuntimeEngine.shared.reload(pluginID: pluginID)
    }

    func setEnabled(_ enabled: Bool, pluginID: String) async throws -> PluginSummary {
        try PluginStore.shared.setEnabled(enabled, for: pluginID)
        if !enabled {
            PluginRuntimeEngine.shared.retireDisabledFallback(pluginID: pluginID)
        }
        if enabled {
            await ensureHostStarted(forceStart: true)
        }
        if let summary: PluginSummary = try? await callSocket(
            method: "setEnabled",
            params: .object(["pluginID": .string(pluginID), "enabled": .bool(enabled)])
        ) {
            return summary
        }
        return try PluginRuntimeEngine.shared.reload(pluginID: pluginID)
    }

    func updateConfig(_ config: [String: JSONValue], pluginID: String) async throws {
        try PluginStore.shared.updateConfig(config, for: pluginID)
        if let _: JSONValue = try? await callSocket(
            method: "updateConfig",
            params: .object(["pluginID": .string(pluginID), "config": .object(config)])
        ) {
            return
        }
        try PluginRuntimeEngine.shared.updateConfig(config, pluginID: pluginID)
    }

    func invokeUIMessage(pluginID: String, method: String, payload: JSONValue) async throws -> JSONValue {
        await ensureHostStarted(forceStart: true)
        do {
            return try await callSocketRaw(
                method: "uiInvoke",
                params: .object([
                    "pluginID": .string(pluginID),
                    "method": .string(method),
                    "payload": payload,
                ])
            )
        } catch {
            if await probeHost() != .standaloneDaemon {
                PluginRuntimeEngine.shared.startIfNeeded()
                return try await PluginRuntimeEngine.shared.invokeUIMessage(pluginID: pluginID, method: method, payload: payload)
            }
            throw error
        }
    }

    func runPetAction(pluginID: String, actionID: String) async throws -> String? {
        do {
            let res = try await callSocketRaw(method: "runPetAction", params: .object([
                "pluginID": .string(pluginID), "actionID": .string(actionID),
            ]))
            return res.objectValue?["text"]?.stringValue
        } catch {
            PluginRuntimeEngine.shared.startIfNeeded()
            return try await PluginRuntimeEngine.shared.invokePetAction(pluginID: pluginID, actionID: actionID)
        }
    }

    func fetchUISlots() async -> PluginUISlotsSnapshot {
        if let snapshot: PluginUISlotsSnapshot = try? await callSocket(method: "getUISlots", params: nil) {
            return snapshot.restrictingToEnabledPlugins(in: PluginStore.shared.readState())
        }
        let url = PluginStore.shared.pluginsDirectory.appendingPathComponent("ui-slots.json")
        // persisted-read: transient live mirror written by the plugin host; never written back by the client.
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(PluginUISlotsSnapshot.self, from: data)
        {
            return decoded.restrictingToEnabledPlugins(in: PluginStore.shared.readState())
        }
        return .empty
    }

    func invokeUISlot(
        pluginID: String,
        surface: String,
        targetID: String,
        payload: JSONValue = .object([:])
    ) async throws -> PluginUIActionResponse {
        await ensureHostStarted(forceStart: true)
        do {
            return try await callSocket(method: "invokeUISlot", params: .object([
                "pluginID": .string(pluginID),
                "surface": .string(surface),
                "targetID": .string(targetID),
                "payload": payload,
            ]))
        } catch {
            PluginRuntimeEngine.shared.startIfNeeded()
            return try await PluginRuntimeEngine.shared.invokeUISlot(
                pluginID: pluginID, surface: surface, targetID: targetID, payload: payload
            )
        }
    }

    func recentLogs(pluginID: String? = nil, limit: Int = 100) async -> [PluginLogEntry] {
        var params: [String: JSONValue] = ["limit": .number(Double(limit))]
        if let pluginID { params["pluginID"] = .string(pluginID) }
        if let entries: [PluginLogEntry] = try? await callSocket(method: "getLogs", params: .object(params)) {
            return entries
        }
        return PluginRuntimeEngine.shared.recentLogs(pluginID: pluginID, limit: limit)
    }

    /// 监督器返回 running 后宿主可能仍在绑定 socket；短暂确认后再决定是否降级。
    private func waitForStandaloneHost() async -> Bool {
        for attempt in 0 ..< 8 {
            if await probeHost() == .standaloneDaemon { return true }
            if attempt < 7 {
                do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return false }
            }
        }
        return false
    }

    private func probeHost() async -> PluginHostMode {
        await pingHost()
    }

    private func pingHost() async -> PluginHostMode {
        do {
            let reply = try await callSocketRaw(method: "ping", params: nil)
            guard reply.objectValue?["ok"]?.boolValue == true else { return .unconfirmed }
            return .standaloneDaemon
        } catch TransportFailure.notConnected {
            return .idle
        } catch {
            return .unconfirmed
        }
    }

    private func callSocket<T: Decodable>(method: String, params: JSONValue?) async throws -> T {
        let raw = try await callSocketRaw(method: method, params: params)
        let data = try JSONEncoder().encode(raw)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func callSocketRaw(method: String, params: JSONValue?) async throws -> JSONValue {
        let path = socketPath
        let req = PluginRPCRequest(method: method, params: params)
        return try await Task.detached(priority: .userInitiated) {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw ApelinError(.unavailable, "无法打开插件宿主连接。")
            }
            defer { close(fd) }
            var noSignal: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else { throw AgentPluginWire.invalid }

            var timeout = timeval(tv_sec: 15, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let utf8 = Array(path.utf8)
            guard utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
                throw ApelinError(.badRequest, "插件宿主通信路径过长。")
            }
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                for i in 0 ..< utf8.count { raw[i] = utf8[i] }
                raw[utf8.count] = 0
            }

            let connected = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connected == 0 else {
                if errno == ENOENT || errno == ECONNREFUSED { throw TransportFailure.notConnected }
                throw ApelinError(.unavailable, "插件宿主连接失败")
            }

            let hostPeer: AppProcessKernelSnapshot?
            if PluginAgentHostRPC.contains(method) {
                guard let peer = PluginAgentHostPeer.host(on: fd), peer.stillOwnsPeer(on: fd) else {
                    throw ApelinError(.denied, "无法确认 Agent 插件宿主身份，已取消请求。")
                }
                hostPeer = peer
            } else {
                hostPeer = nil
            }
            let data = try JSONEncoder().encode(req)
            guard PluginHostServer.writeFrame(fd: fd, payload: data),
                  let replyData = PluginHostServer.readFrame(fd: fd)
            else {
                throw ApelinError(.unavailable, "插件宿主未按时回复或已断开连接。")
            }

            if let hostPeer, !hostPeer.stillOwnsPeer(on: fd) {
                throw ApelinError(.unavailable, "Agent 插件宿主已变更，无法确认操作结果。")
            }
            let resp = try JSONDecoder().decode(PluginRPCResponse.self, from: replyData)
            guard resp.id == req.id else { throw AgentPluginWire.invalid }
            if let error = resp.error {
                throw ApelinError(.internal, error)
            }
            return resp.result ?? .null
        }.value
    }
}
