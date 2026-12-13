import ApelinCore
import ApelinProtocol
import Foundation

/// daemon 只校验身份、逐次批准与纯数据路由，绝不载入 JS、文件路径或内置工具。
enum AgentPluginHandler {
    static func handle(_ request: HostRequest, host: SessionHost) async -> HostReply {
        switch request.operation {
        case .agentPluginSync:
            guard request.caller == .app, let source = request.applicationPeer, request.descriptors.isEmpty else { return request.fail(denied) }
            return await request.serve(AgentPluginSyncRequest.self) {
                let response = try await host.pluginRelay.sync($0, source: source)
                await host.registry.bindPetHUDPluginRelay(host.pluginRelay)
                return response
            }
        case .agentPluginReply:
            guard request.caller == .app, let source = request.applicationPeer, request.descriptors.isEmpty else { return request.fail(denied) }
            return await request.serve(AgentPluginReplyRequest.self) {
                try await host.pluginRelay.reply($0, source: source); return Acknowledged()
            }
        case .agentPluginCatalog:
            return await request.serve(AgentPluginCatalogRequest.self) { catalog in
                _ = try await session(catalog.sessionID, request: request, host: host)
                return await AgentPluginCatalogResponse(instances: host.pluginRelay.catalog())
            }
        case .agentPluginDispatch:
            return await request.serve(AgentPluginDispatchRequest.self) { dispatch in
                let invocation = dispatch.invocation
                try invocation.validate()
                let entry = try await session(invocation.sessionID, request: request, host: host)
                // 所有模式逐次批准：没有 relaxed／preset／session 凭证，也不能消费另一个工具的批准。
                guard UUID(uuidString: dispatch.approvalID) != nil,
                      let event = await host.registry.lastEvent(entry.task.taskID, kind: "approvalRequested", field: "approvalID", equals: dispatch.approvalID),
                      let asked = event.payload,
                      asked["tool"] == .string(invocation.approvalTool),
                      asked["toolCallID"] == .string(invocation.toolCallID),
                      asked["projectID"] == .string(entry.project.id), asked["workingDirectory"] == .string("."),
                      asked["allowsSessionScope"] == .bool(false),
                      let arguments = asked["arguments"]?.stringValue,
                      try AgentPluginWire.parse(arguments) == invocation.approvalArguments,
                      await AgentSessionTable.shared.consume(entry.sessionID, approvalID: dispatch.approvalID, task: entry.task.taskID) else { throw denied }
                let result = try await host.pluginRelay.dispatch(invocation, taskID: entry.task.taskID.rawValue, approvalSequence: event.seq.rawValue)
                _ = try await session(invocation.sessionID, request: request, host: host)
                return AgentPluginDispatchResponse(resultJSON: result)
            }
        default: return request.fail(denied)
        }
    }
    private static var denied: ApelinError { ApelinError(.denied, "插件桥仅接受原会话的精确逐次批准；不能转授、代批或重放。") }
    private static func session(_ id: String, request: HostRequest, host: SessionHost) async throws -> AgentSessionTable.Entry {
        guard request.descriptors.isEmpty, case let .worker(.agent, instance?) = request.caller, instance == id,
              let entry = await AgentSessionTable.shared.entry(id), request.workerTaskID == entry.task.taskID,
              let task = await host.registry.record(entry.task.taskID), !task.state.isTerminal, !task.cancelRequested else { throw denied }
        return entry
    }
}
