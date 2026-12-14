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

    // 只有 connect 确认宿主不可达时才允许本地执行。写帧后无法判断对端是否已经执行。
    private enum TransportFailure: Error { case notConnected }

    private static let hostUnavailable = String(localized: "Could not verify the plugin host. Pull to refresh. If this persists after an update, save your work, restart userspace, then reopen Apelin.")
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
        await resolveMode(forceStart: false)
    }

    func ensureHostStarted(forceStart: Bool = false) async {
        _ = await resolveMode(forceStart: forceStart)
    }

    private func resolveMode(forceStart: Bool) async -> PluginHostMode {
        // 只有探活可以重试。宿主开始持锁和实际可用之间存在短暂间隔。
        let initial = await probeHost()
        guard initial == .idle else { return initial }
        let needed = forceStart || PluginStore.shared.readState().hasEnabledPlugins
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        var status = try? await ApelinService.app.pluginHostEnsure(forceStart: forceStart)
        var nextCheck = ProcessInfo.processInfo.systemUptime + 0.2
        while !Task.isCancelled {
            let mode = await probeHost()
            guard mode == .idle else { return mode }
            if !needed, status?.running != true { return .idle }
            let now = ProcessInfo.processInfo.systemUptime
            if now >= deadline { break }
            if status?.running == true, now >= nextCheck {
                // 旧进程可能仍在释放锁。只请会话服务协调单实例，不重启或重放请求。
                if let next = try? await ApelinService.app.pluginHostEnsure(forceStart: forceStart) { status = next }
                nextCheck = ProcessInfo.processInfo.systemUptime + 0.4
            }
            do { try await Task.sleep(nanoseconds: 180_000_000) } catch { return .unconfirmed }
        }
        guard !Task.isCancelled, status?.running != true else { return .unconfirmed }
        guard needed else { return .idle }
        PluginRuntimeEngine.shared.startIfNeeded()
        return .inProcessFallback
    }

    func listSummaries(mode: PluginHostMode? = nil) async -> [PluginSummary] {
        let resolved: PluginHostMode
        if let mode { resolved = mode } else { resolved = await currentMode() }
        let summaries: [PluginSummary]?
        switch resolved {
        case .standaloneDaemon:
            do {
                summaries = try await callSocket(method: "listPlugins", params: nil)
            } catch {
                return PluginStore.shared.reconciledSummaries(nil, hostIssue: "无法读取插件列表。\(error.readableMessage)")
            }
        case .idle, .inProcessFallback:
            summaries = PluginRuntimeEngine.shared.listSummaries()
        case .unconfirmed:
            return PluginStore.shared.reconciledSummaries(nil, hostIssue: Self.hostUnavailable)
        }
        return PluginStore.shared.reconciledSummaries(summaries)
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
        if !enabled {
            PluginRuntimeEngine.shared.retireDisabledFallback(pluginID: pluginID)
        }
        // 关闭也会碰到换版。先等独立宿主完成交接，不能把身份未确认当作没有宿主。
        let mode = await resolveMode(forceStart: enabled)
        try Task.checkCancellation()
        let summaries: [PluginSummary]
        switch mode {
        case .standaloneDaemon:
            summaries = try await callSocket(method: "syncState", params: nil)
        case .idle, .inProcessFallback:
            PluginRuntimeEngine.shared.syncWithDisk()
            summaries = PluginRuntimeEngine.shared.listSummaries()
        case .unconfirmed:
            throw ApelinError(.unavailable, Self.hostUnavailable)
        }
        guard let saved = PluginStore.shared.pluginRecord(id: pluginID) else {
            throw PluginStoreError.pluginNotFound(pluginID)
        }
        guard saved.enabled == enabled,
              let summary = summaries.first(where: { $0.manifest == saved.manifest }),
              summary.enabled == enabled, enabled || summary.state == .disabled else {
            throw ApelinError(.conflict, "插件宿主返回的运行状态与开关不一致。")
        }
        return summary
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

    private func probeHost() async -> PluginHostMode {
        let first = await pingHost()
        guard first == .unconfirmed else { return first }
        // 换版时旧进程会关闭连接。只重新探活，不重发业务帧。
        do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return .unconfirmed }
        return await pingHost()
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

            // 探活不能像执行插件一样长时间阻塞设置页。
            var timeout = timeval(tv_sec: method == "ping" ? 1 : 15, tv_usec: 0)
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

            let hostPeer = PluginAgentHostPeer.host(on: fd)
            guard hostPeer?.stillOwnsPeer(on: fd) == true else {
                throw ApelinError(.denied, "无法确认对端是 Apelin 的插件宿主，已取消请求。")
            }
            let data = try JSONEncoder().encode(req)
            guard PluginHostServer.writeFrame(fd: fd, payload: data),
                  let replyData = PluginHostServer.readFrame(fd: fd)
            else {
                throw ApelinError(.unavailable, "插件宿主未按时回复或已断开连接。")
            }

            guard hostPeer?.stillOwnsPeer(on: fd) == true else {
                throw ApelinError(.unavailable, "插件宿主已变更，无法确认操作结果。")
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
