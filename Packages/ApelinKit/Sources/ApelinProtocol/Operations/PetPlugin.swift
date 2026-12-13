import ApelinCore
import Foundation

/// 只在会话后台与本次安装的独立 JS 宿主之间使用。窗口仍只提交一次性 UUID。
public struct PetPluginRequest: Codable, Sendable, Equatable {
    public static let clickNotification = "com.xyzl.apelin.pet-action-queued"
    public enum Operation: String, Codable, Sendable { case catalog, invoke }
    public let operation: Operation
    public let id: UUID
    public let expiresUptime: TimeInterval
    public let action: AgentPluginPetAction?

    public init(id: UUID = UUID(), action: AgentPluginPetAction? = nil, now: TimeInterval) {
        self.operation = action == nil ? .catalog : .invoke
        self.id = id
        self.action = action
        self.expiresUptime = now + (action == nil ? 0.8 : 6)
    }

    public func validate(now: TimeInterval) throws {
        guard now.isFinite, now >= 0, expiresUptime.isFinite, expiresUptime > now,
              expiresUptime <= now + (operation == .catalog ? 0.8 : 6),
              (operation == .invoke) == (action != nil) else { throw AgentPluginWire.invalid }
        if let action {
            try action.validate()
            guard action.binding.source == .jsHost else { throw AgentPluginWire.invalid }
        }
    }

    public func invocation(now: TimeInterval) throws -> PluginAgentHostDispatchRequest {
        try validate(now: now)
        guard let action else { throw AgentPluginWire.invalid }
        let binding = action.binding
        return PluginAgentHostDispatchRequest(invocationID: id,
            binding: PluginAgentHostBinding(pluginID: binding.pluginID, version: binding.version,
                                            contentDigest: binding.reviewDigest, instanceID: binding.instanceID),
            kind: .petAction, member: action.identifier, arguments: .object([:]), expiresUptime: expiresUptime)
    }
}

/// 点击回执不携带展示数据。下一次目录查询重新校验运行实例，避免展示已停用插件的迟到结果。
public struct PetPluginReply: Codable, Sendable, Equatable {
    public let id: UUID
    public let operation: PetPluginRequest.Operation
    public let actions: [AgentPluginPetAction]
    public let bubble: AgentPluginPetBubble?

    public init(request: PetPluginRequest, actions: [AgentPluginPetAction] = [], bubble: AgentPluginPetBubble? = nil) {
        self.id = request.id
        self.operation = request.operation
        self.actions = actions
        self.bubble = bubble
    }

    public func validate(for request: PetPluginRequest, now: TimeInterval) throws {
        try request.validate(now: now)
        guard id == request.id, operation == request.operation, actions.count <= 4,
              operation == .catalog || (actions.isEmpty && bubble == nil) else { throw AgentPluginWire.invalid }
        var keys: Set<String> = []
        var bindings: [String: AgentPluginBinding] = [:]
        for action in actions {
            try action.validate()
            let binding = action.binding
            guard binding.source == .jsHost, keys.insert(binding.pluginID + "/" + action.identifier).inserted,
                  bindings[binding.pluginID].map({ $0 == binding }) ?? true else { throw AgentPluginWire.invalid }
            bindings[binding.pluginID] = binding
        }
        if let bubble {
            try bubble.validate()
            guard bubble.binding.source == .jsHost, bubble.expiresUptime > now,
                  bubble.expiresUptime <= now + bubble.duration,
                  bindings[bubble.binding.pluginID].map({ $0 == bubble.binding }) ?? true else { throw AgentPluginWire.invalid }
        }
    }
}
