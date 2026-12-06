import ApelinProtocol

/// 仅主应用设置页；不加入 agent/diagnostics/environment 权限表，HUD 也不能连接通用服务。
enum PetHUDHandler: DomainHandler {
    static func handle(_ request: HostRequest, host: SessionHost) async -> HostReply {
        guard request.caller == .app, request.descriptors.isEmpty else {
            return request.fail(ApelinError(.denied, "桌宠设置仅接受真实主应用的无描述符请求。"))
        }
        guard let source = request.applicationPeer else {
            return request.fail(ApelinError(.denied, "没有代理提供的主应用内核来源，未接纳桌宠设置请求。"))
        }
        switch request.operation {
        case .petHUDStatus:
            return await request.serve(PetHUDStatusRequest.self) { _ in await host.petHUD.status() }
        case .petHUDConfigure:
            return await request.serve(PetHUDConfigureRequest.self) { change in
                try await host.petHUD.configure(change, source: source)
            }
        default:
            return request.fail(ApelinError(.badRequest, "该操作不属于桌宠设置。"))
        }
    }
}
