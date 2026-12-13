import ApelinCore
import ApelinProtocol
import CAppProcessIdentity
import CApelinPetControl
import Darwin
import Foundation

/// 只在独立宿主内响应同一安装的后台。连接拥有内核快照，不向 JS 暴露连接或后台身份。
final class PetPluginServer: @unchecked Sendable {
    private static let slots = DispatchSemaphore(value: 2)
    private let fd: Int32
    private let peer: UnsafeMutablePointer<APDaemonPeerSnapshot>
    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private init?(fd: Int32) {
        let suffix = "/Applications/Apelin.app/Apelin"
        guard let own = AppProcessKernelSnapshot.read(pid: getpid()), own.isMobile,
              own.identity.role == .pluginHost, own.hasTrustedExecutable, own.executable.hasSuffix(suffix),
              let storage = calloc(1, MemoryLayout<APDaemonPeerSnapshot>.stride) else { return nil }
        let prefix = String(own.executable.dropLast(suffix.count))
        let peer = storage.bindMemory(to: APDaemonPeerSnapshot.self, capacity: 1)
        guard APDaemonPeerRead(fd, prefix.isEmpty ? "/" : prefix, peer) else { free(peer); return nil }
        self.peer = peer
        self.fd = fd
    }

    deinit { free(peer); close(fd); Self.slots.signal() }

    static func handle(fd: Int32, engine: PluginRuntimeEngine) {
        guard slots.wait(timeout: .now()) == .success else { close(fd); return }
        guard let connection = PetPluginServer(fd: fd) else { slots.signal(); close(fd); return }
        var body = Data(count: Int(AP_PET_PLUGIN_MAX_BYTES))
        var length = 0
        guard body.withUnsafeMutableBytes({ APPetPluginReceive(fd, connection.peer, $0.baseAddress, $0.count, &length) }),
              let request = try? JSONCoding.decode(PetPluginRequest.self, from: Data(body.prefix(length))),
              (try? request.validate(now: now)) != nil, APDaemonPeerMatches(fd, connection.peer) else { return }
        Task.detached {
            defer { withExtendedLifetime(connection) {} }
            do {
                let reply = try await connection.process(request, engine: engine)
                try reply.validate(for: request, now: now)
                let bytes = try JSONCoding.encode(reply)
                _ = bytes.withUnsafeBytes { APPetPluginReply(fd, connection.peer, $0.baseAddress, $0.count) }
            } catch {
                // 关闭本次连接即未确认。绝不回传异常正文，也不重试已派发的点击。
                return
            }
        }
    }

    private func process(_ request: PetPluginRequest, engine: PluginRuntimeEngine) async throws -> PetPluginReply {
        try request.validate(now: Self.now)
        guard APDaemonPeerMatches(fd, peer) else { throw AgentPluginWire.invalid }
        let entries = try PluginAgentHostAdapter.catalog(engine: engine)
        var actions: [AgentPluginPetAction] = []
        var latest: AgentPluginPetBubble?
        for entry in entries {
            // 与主应用沿用同一套成员、数量及实例校验，异常插件不影响其他目录项。
            guard let offer = try? PluginAgentHostOffer(entry) else { continue }
            actions.append(contentsOf: offer.petActions.prefix(4 - actions.count))
            if let event = entry.petBubble, event.expiresUptime > Self.now,
               latest.map({ event.expiresUptime - event.duration > $0.expiresUptime - $0.duration }) ?? true {
                latest = event
            }
        }
        switch request.operation {
        case .catalog:
            return PetPluginReply(request: request, actions: actions, bubble: latest)
        case .invoke:
            let invocation = try request.invocation(now: Self.now)
            guard let action = request.action, actions.contains(action),
                  let entry = entries.first(where: { $0.binding == invocation.binding }),
                  let context = engine.agentHostContexts().first(where: { $0.agentHostIdentity.matches(entry.binding) }),
                  APDaemonPeerMatches(fd, peer) else { throw AgentPluginWire.invalid }
            // 原调用账本按窗口票据 ID 去重；执行前后复核开关、内容摘要和注册代次。
            let response = try await PluginAgentHostAdapter.dispatch(invocation, engine: engine)
            if let text = response.petText, !text.isEmpty {
                try context.acceptPetResult(text, binding: entry.binding, previousID: entry.petBubble?.id,
                                            deadline: request.expiresUptime)
            }
            return PetPluginReply(request: request)
        }
    }
}
