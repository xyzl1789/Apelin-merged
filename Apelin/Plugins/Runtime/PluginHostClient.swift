import Darwin
import Foundation
import ApelinCore
import ApelinProtocol

enum PluginHostMode: String, Sendable {
    case standaloneDaemon
    case inProcessFallback
    case idle
}

/// App-side & HUD-side client for communicating with the plugin runtime.
///
/// Prefers the standalone `Luros --plugin-host` mobile process supervised by
/// `lurosd-session`; automatically falls back to the in-process `PluginRuntimeEngine`
/// when `lurosd` is unavailable (per `AGENTS.md`).
final class PluginHostClient: @unchecked Sendable {
    static let shared = PluginHostClient()

    // 只有 connect 确认宿主不可达时才允许本地执行。写帧后无法判断对端是否已经执行。
    private enum TransportFailure: Error { case notConnected }

    private let socketPath: String

    init(uid: UInt32 = geteuid()) {
        self.socketPath = PluginPaths.socketPath(uid: uid)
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
        if await pingSocket() {
            return .standaloneDaemon
        }
        if let status = try? await ApelinService.app.pluginHostEnsure(forceStart: false), status.running {
            if await pingSocket() {
                return .standaloneDaemon
            }
        }
        if PluginStore.shared.readState().hasEnabledPlugins {
            PluginRuntimeEngine.shared.startIfNeeded()
            return .inProcessFallback
        }
        return .idle
    }

    func ensureHostStarted(forceStart: Bool = false) async {
        if await pingSocket() { return }
        if let status = try? await ApelinService.app.pluginHostEnsure(forceStart: forceStart), status.running {
            return
        }
        if forceStart || PluginStore.shared.readState().hasEnabledPlugins {
            PluginRuntimeEngine.shared.startIfNeeded()
        }
    }

    func listSummaries() async -> [PluginSummary] {
        if let summaries: [PluginSummary] = try? await callSocket(method: "listPlugins", params: nil) {
            return summaries
        }
        await ensureHostStarted(forceStart: false)
        if let summaries: [PluginSummary] = try? await callSocket(method: "listPlugins", params: nil) {
            return summaries
        }
        PluginRuntimeEngine.shared.startIfNeeded()
        return PluginRuntimeEngine.shared.listSummaries()
    }

    func reloadAll() async -> [PluginSummary] {
        await ensureHostStarted(forceStart: true)
        do {
            return try await callSocket(method: "reloadAll", params: nil)
        } catch TransportFailure.notConnected {
            PluginRuntimeEngine.shared.reloadAll()
            return PluginRuntimeEngine.shared.listSummaries()
        } catch {
            NSLog("插件重载结果未确认，未重复执行：%@", error.localizedDescription)
            return (try? await callSocket(method: "listPlugins", params: nil)) ?? []
        }
    }

    func reload(pluginID: String) async throws -> PluginSummary {
        await ensureHostStarted(forceStart: false)
        do {
            return try await callSocket(method: "reloadPlugin", params: .object(["pluginID": .string(pluginID)]))
        } catch TransportFailure.notConnected {
            return try PluginRuntimeEngine.shared.reload(pluginID: pluginID)
        }
    }

    func setEnabled(_ enabled: Bool, pluginID: String) async throws -> PluginSummary {
        // 只写一次。独立宿主和本地回退均从同一份状态同步。
        try PluginStore.shared.setEnabled(enabled, for: pluginID)
        if enabled { await ensureHostStarted(forceStart: true) }
        do {
            let summaries: [PluginSummary] = try await callSocket(method: "syncState", params: nil)
            guard let summary = summaries.first(where: { $0.manifest.id == pluginID }) else {
                throw PluginStoreError.pluginNotFound(pluginID)
            }
            return summary
        } catch TransportFailure.notConnected {
            PluginRuntimeEngine.shared.syncWithDisk()
            guard let summary = PluginRuntimeEngine.shared.listSummaries().first(where: { $0.manifest.id == pluginID }) else {
                throw PluginStoreError.pluginNotFound(pluginID)
            }
            return summary
        }
    }

    func updateConfig(_ config: [String: JSONValue], pluginID: String) async throws {
        try PluginStore.shared.updateConfig(config, for: pluginID)
        do {
            _ = try await callSocketRaw(method: "syncState", params: nil)
        } catch TransportFailure.notConnected {
            PluginRuntimeEngine.shared.syncWithDisk()
        }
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
        } catch TransportFailure.notConnected {
            PluginRuntimeEngine.shared.startIfNeeded()
            return try await PluginRuntimeEngine.shared.invokeUIMessage(pluginID: pluginID, method: method, payload: payload)
        }
    }

    func runPetAction(pluginID: String, actionID: String) async throws -> String? {
        do {
            let res = try await callSocketRaw(method: "runPetAction", params: .object([
                "pluginID": .string(pluginID), "actionID": .string(actionID),
            ]))
            return res.objectValue?["text"]?.stringValue
        } catch TransportFailure.notConnected {
            PluginRuntimeEngine.shared.startIfNeeded()
            return try await PluginRuntimeEngine.shared.invokePetAction(pluginID: pluginID, actionID: actionID)
        }
    }

    func fetchUISlots() async -> PluginUISlotsSnapshot {
        if let snapshot: PluginUISlotsSnapshot = try? await callSocket(method: "getUISlots", params: nil) {
            return snapshot
        }
        let url = PluginStore.shared.pluginsDirectory.appendingPathComponent("ui-slots.json")
        // persisted-read: transient live mirror written by the plugin host; never written back by the client.
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(PluginUISlotsSnapshot.self, from: data)
        {
            return decoded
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
        } catch TransportFailure.notConnected {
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

    func pingSocket() async -> Bool {
        (try? await callSocketRaw(method: "ping", params: nil)) != nil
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
                throw ApelinError(.unavailable, "Unable to open plugin socket")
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
                throw ApelinError(.badRequest, "Plugin socket path too long")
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

            let hostPeer = PluginAgentHostRPC.contains(method) ? PluginAgentHostPeer.host(on: fd) : nil
            if PluginAgentHostRPC.contains(method), hostPeer?.stillOwnsPeer(on: fd) != true { throw AgentPluginWire.invalid }
            let data = try JSONEncoder().encode(req)
            guard PluginHostServer.writeFrame(fd: fd, payload: data),
                  let replyData = PluginHostServer.readFrame(fd: fd)
            else {
                throw ApelinError(.unavailable, "Plugin host closed the connection")
            }

            if PluginAgentHostRPC.contains(method), hostPeer?.stillOwnsPeer(on: fd) != true { throw AgentPluginWire.invalid }
            let resp = try JSONDecoder().decode(PluginRPCResponse.self, from: replyData)
            guard resp.id == req.id else { throw AgentPluginWire.invalid }
            if let error = resp.error {
                throw ApelinError(.internal, error)
            }
            return resp.result ?? .null
        }.value
    }
}
