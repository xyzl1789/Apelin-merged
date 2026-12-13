import ApelinCore
import Foundation

/// JS 宿主自己的内容身份；不是旧授权摘要，也不授予 Native 或 Agent 批准。
public struct PluginAgentHostBinding: Codable, Sendable, Hashable {
    public let pluginID: String
    public let version: String
    public let contentDigest: String
    public let instanceID: UUID

    public init(pluginID: String, version: String, contentDigest: String, instanceID: UUID) {
        self.pluginID = pluginID
        self.version = version
        self.contentDigest = contentDigest
        self.instanceID = instanceID
    }

    public func validate() throws {
        guard PluginManifest.isValidID(pluginID), !version.isEmpty, version.utf8.count <= 128,
              contentDigest.utf8.count == 64,
              contentDigest.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) }) else {
            throw AgentPluginWire.invalid
        }
    }
}

public struct PluginAgentHostCatalogEntry: Codable, Sendable, Equatable {
    public let binding: PluginAgentHostBinding
    public let tools: [PluginToolDescriptor]
    public let hooks: [PluginHookEvent]
    public let petActions: [PluginPetAction]
    /// 宿主在 JS 队列上捕获的当前事件；绑定与首次截止时间均不由 JS 提供。
    public let petBubble: AgentPluginPetBubble?

    public init(binding: PluginAgentHostBinding, tools: [PluginToolDescriptor], hooks: [PluginHookEvent], petActions: [PluginPetAction],
                petBubble: AgentPluginPetBubble? = nil) {
        self.binding = binding
        self.tools = tools
        self.hooks = hooks
        self.petActions = petActions
        self.petBubble = petBubble
    }
}

public enum PluginAgentHostMemberKind: String, Codable, Sendable {
    case tool, hook, petAction
}

/// 调用只接受目录发布的精确实例；截止时间来自首次领取，调用失败不能改投另一宿主。
public struct PluginAgentHostDispatchRequest: Codable, Sendable {
    public let invocationID: UUID
    public let binding: PluginAgentHostBinding
    public let kind: PluginAgentHostMemberKind
    public let member: String
    public let arguments: JSONValue
    public let meta: JSONValue
    public let expiresUptime: TimeInterval

    public init(invocationID: UUID, binding: PluginAgentHostBinding, kind: PluginAgentHostMemberKind,
                member: String, arguments: JSONValue, meta: JSONValue = .object([:]), expiresUptime: TimeInterval) {
        self.invocationID = invocationID
        self.binding = binding
        self.kind = kind
        self.member = member
        self.arguments = arguments
        self.meta = meta
        self.expiresUptime = expiresUptime
    }

    public func validate(now: TimeInterval) throws {
        try binding.validate()
        guard now.isFinite, now >= 0, expiresUptime.isFinite, expiresUptime > now,
              expiresUptime <= now + 8, !member.isEmpty, member.utf8.count <= 256,
              case .object = arguments, case .object = meta,
              try JSONCoding.encode(self).count <= 64 * 1024 else { throw AgentPluginWire.invalid }
    }
}

/// 不丢弃上游 card、参数／输出改写或提示段；Agent 是否可以消费仍由原批准链另行决定。
public struct PluginAgentHostDispatchResponse: Codable, Sendable, Equatable {
    public let invocationID: UUID
    public let binding: PluginAgentHostBinding
    public let kind: PluginAgentHostMemberKind
    public let tool: PluginToolCallOutcome?
    public let hook: PluginHookOutcome?
    public let petText: String?

    public init(invocationID: UUID, binding: PluginAgentHostBinding, kind: PluginAgentHostMemberKind,
                tool: PluginToolCallOutcome? = nil, hook: PluginHookOutcome? = nil, petText: String? = nil) {
        self.invocationID = invocationID
        self.binding = binding
        self.kind = kind
        self.tool = tool
        self.hook = hook
        self.petText = petText
    }

    public func validate(for request: PluginAgentHostDispatchRequest, now: TimeInterval) throws {
        guard invocationID == request.invocationID, binding == request.binding, kind == request.kind,
              now.isFinite, now < request.expiresUptime,
              try JSONCoding.encode(self).count <= 64 * 1024 else { throw AgentPluginWire.invalid }
        switch kind {
        case .tool: guard tool != nil, hook == nil, petText == nil else { throw AgentPluginWire.invalid }
        case .hook: guard hook != nil, tool == nil, petText == nil else { throw AgentPluginWire.invalid }
        case .petAction: guard hook == nil, tool == nil else { throw AgentPluginWire.invalid }
        }
    }
}

public extension AgentPluginInvocation {
    /// 完整上游响应是带来源的插件数据，不能被改装为另一实例、原工具结果或批准对象。
    func validateHostOutcome(_ value: JSONValue) throws {
        guard binding.source == .jsHost, value["source"] == .string("jsHost"),
              value["contentDigest"] == .string(binding.reviewDigest), let raw = value["upstream"] else { throw AgentPluginWire.invalid }
        let response = try JSONCoding.decode(PluginAgentHostDispatchResponse.self, from: JSONCoding.encode(raw))
        guard response.invocationID == requestID,
              response.binding.pluginID == binding.pluginID, response.binding.version == binding.version,
              response.binding.contentDigest == binding.reviewDigest, response.binding.instanceID == binding.instanceID,
              try JSONCoding.decode(JSONValue.self, from: JSONCoding.encode(response)) == raw,
              response.petText == nil else { throw AgentPluginWire.invalid }
        if let hook {
            guard response.kind == .hook, response.tool == nil, let outcome = response.hook,
                  value["blocked"] == .bool(hook == .preToolUse && outcome.blocked),
                  outcome.card.map({ $0.pluginID == binding.pluginID }) ?? true else { throw AgentPluginWire.invalid }
        } else {
            guard response.kind == .tool, response.hook == nil, let outcome = response.tool,
                  value["text"] == .string(outcome.text), value["isError"] == .bool(outcome.isError),
                  outcome.card.map({ $0.pluginID == binding.pluginID }) ?? true else { throw AgentPluginWire.invalid }
        }
    }
}

public enum PluginAgentHostRPC {
    public static let catalog = "agent.catalog"
    public static let dispatch = "agent.dispatch"
    public static let cancel = "agent.cancel"
    public static func contains(_ method: String) -> Bool {
        method == catalog || method == dispatch || method == cancel
    }
}
