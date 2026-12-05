import ApelinAgent
import ApelinProtocol

public extension ChannelHostBackend {
    func pluginCatalog() async throws -> [AgentPluginInstance] {
        try await service.agentPluginCatalog(AgentPluginCatalogRequest(sessionID: sessionID)).instances
    }
    func pluginDispatch(_ request: AgentPluginDispatchRequest) async throws -> AgentPluginDispatchResponse {
        guard request.invocation.sessionID == sessionID else { throw ApelinError(.denied, "不能以另一会话派发插件。") }
        return try await service.agentPluginDispatch(request)
    }
}
