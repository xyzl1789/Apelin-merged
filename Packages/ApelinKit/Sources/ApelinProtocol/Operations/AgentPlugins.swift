import ApelinCore
import Foundation

/// 仅传纯数据：不携带脚本、路径、root 能力或内置工具的审批凭证。
public enum AgentPluginHook: String, Codable, Sendable, CaseIterable {
    case beforePrompt = "BeforePrompt", preToolUse = "PreToolUse"
    case postToolUse = "PostToolUse", afterTurn = "AfterTurn"
}

/// nil 保留旧人工审核宿主；jsHost 只标记新 JS 运行时内容身份，不继承任何旧授权。
public enum AgentPluginBindingSource: String, Codable, Sendable { case jsHost }

public struct AgentPluginBinding: Codable, Sendable, Hashable {
    public let pluginID: String
    public let version: String
    public let reviewDigest: String
    public let instanceID: UUID
    public let source: AgentPluginBindingSource?
    public init(pluginID: String, version: String, reviewDigest: String, instanceID: UUID, source: AgentPluginBindingSource? = nil) {
        self.pluginID = pluginID; self.version = version
        self.reviewDigest = reviewDigest; self.instanceID = instanceID; self.source = source
    }
    public func validate() throws {
        let validID = source == .jsHost ? PluginManifest.isValidID(pluginID) :
            (1 ... 64).contains(pluginID.utf8.count) && pluginID.utf8.allSatisfy({
                (97 ... 122).contains($0) || (48 ... 57).contains($0) || [45, 46].contains($0)
            })
        guard validID, !version.isEmpty, version.utf8.count <= 128,
        reviewDigest.utf8.count == 64, reviewDigest.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) }) else {
            throw AgentPluginWire.invalid
        }
    }
}

public struct AgentPluginInstance: Codable, Sendable, Equatable {
    public let binding: AgentPluginBinding
    public let toolsJSON: String
    public let hooks: [AgentPluginHook]
    public init(binding: AgentPluginBinding, toolsJSON: String, hooks: [AgentPluginHook]) {
        self.binding = binding; self.toolsJSON = toolsJSON; self.hooks = hooks
    }
    public func tools() throws -> [JSONValue] {
        try binding.validate()
        guard hooks.count <= 4, Set(hooks).count == hooks.count,
              case let .array(tools) = try AgentPluginWire.parse(toolsJSON), tools.count <= 32 else { throw AgentPluginWire.invalid }
        var names: Set<String> = []
        for tool in tools {
            guard case let .object(fields) = tool,
                  Set(fields.keys) == ["name", "localName", "pluginID", "reviewDigest", "description", "parameters", "isReadOnly"],
                  tool["pluginID"] == .string(binding.pluginID), tool["reviewDigest"] == .string(binding.reviewDigest),
                  tool["isReadOnly"] == .bool(false), let name = tool["name"]?.stringValue,
                  name.hasPrefix("xyzl_plugin_"), name.utf8.count <= 64,
                  name.utf8.allSatisfy({ (97 ... 122).contains($0) || (48 ... 57).contains($0) || $0 == 95 }),
                  !name.contains("__"), !name.hasSuffix("_"), names.insert(name).inserted,
                  let description = tool["description"]?.stringValue, description.utf8.count <= 2048,
                  tool["parameters"]?["type"] == .string("object"),
                  tool["parameters"]?["properties"]?["reason"] == nil else { throw AgentPluginWire.invalid }
        }
        return tools
    }
    public func contains(_ invocation: AgentPluginInvocation) throws -> Bool {
        guard binding == invocation.binding else { return false }
        if let hook = invocation.hook { return hooks.contains(hook) }
        return try tools().contains { $0["name"]?.stringValue == invocation.member }
    }
}

/// 同一个请求、会话、实例、成员及全部输入才是同一次批准；没有会话级或预设授权。
public struct AgentPluginInvocation: Codable, Sendable, Hashable {
    public let requestID: UUID
    public let sessionID: String
    public let toolCallID: String
    public let binding: AgentPluginBinding
    public let member: String
    public let hook: AgentPluginHook?
    public let argumentsJSON: String
    public init(requestID: UUID = UUID(), sessionID: String, toolCallID: String, binding: AgentPluginBinding,
                member: String, hook: AgentPluginHook? = nil, argumentsJSON: String) {
        self.requestID = requestID; self.sessionID = sessionID; self.toolCallID = toolCallID
        self.binding = binding; self.member = member; self.hook = hook; self.argumentsJSON = argumentsJSON
    }
    public var approvalTool: String { hook.map { "plugin_hook_" + $0.rawValue } ?? member }
    public var approvalArguments: JSONValue {
        var fields: [String: JSONValue] = ["requestID": .string(requestID.uuidString), "sessionID": .string(sessionID),
                 "toolCallID": .string(toolCallID), "pluginID": .string(binding.pluginID),
                 "version": .string(binding.version), "reviewDigest": .string(binding.reviewDigest),
                 "instanceID": .string(binding.instanceID.uuidString), "member": .string(member),
                 "kind": .string(hook == nil ? "tool" : "hook"), "argumentsJSON": .string(argumentsJSON)]
        if let source = binding.source {
            fields["source"] = .string(source.rawValue)
            fields["contentDigest"] = .string(binding.reviewDigest)
        }
        return .object(fields)
    }
    public func validate() throws {
        guard try JSONCoding.encode(approvalArguments).count <= 64 * 1024 else { throw AgentPluginWire.invalid }
        try binding.validate()
        guard UUID(uuidString: sessionID) != nil, !toolCallID.isEmpty, toolCallID.utf8.count <= 256,
              !member.isEmpty, member.utf8.count <= 64, hook == nil || hook?.rawValue == member,
              case .object = try AgentPluginWire.parse(argumentsJSON) else { throw AgentPluginWire.invalid }
    }
    public func result(_ json: String) throws -> JSONValue {
        let value = try AgentPluginWire.parse(json)
        guard case let .object(fields) = value else { throw AgentPluginWire.invalid }
        let hostFields: Set<String> = binding.source == .jsHost ? ["source", "contentDigest", "upstream"] : []
        if binding.source == .jsHost { try validateHostOutcome(value) }
        if let hook {
            guard Set(fields.keys) == Set(["blocked", "annotations"]).union(hostFields), let blocked = value["blocked"]?.boolValue,
                  case let .array(annotations)? = value["annotations"], annotations.count <= 8 else { throw AgentPluginWire.invalid }
            var didBlock = false
            for annotation in annotations {
                guard case let .object(fields) = annotation,
                      Set(fields.keys) == ["pluginID", "reviewDigest", "event", "value"],
                      annotation["pluginID"] == .string(binding.pluginID), annotation["reviewDigest"] == .string(binding.reviewDigest),
                      annotation["event"] == .string(hook.rawValue), case let .object(body)? = annotation["value"] else { throw AgentPluginWire.invalid }
                let allowed: Set<String> = hook == .preToolUse ? ["block", "reason"] : hook == .beforePrompt ? ["prompt"] : ["note"]
                guard Set(body.keys).isSubset(of: allowed) else { throw AgentPluginWire.invalid }
                for (key, field) in body {
                    if key == "block" {
                        guard let flag = field.boolValue else { throw AgentPluginWire.invalid }
                        didBlock = didBlock || flag
                    } else {
                        guard let text = field.stringValue, text.utf8.count <= 16 * 1024 else { throw AgentPluginWire.invalid }
                    }
                }
            }
            guard blocked == didBlock, hook == .preToolUse || !blocked else { throw AgentPluginWire.invalid }
        } else {
            guard Set(fields.keys) == Set(["pluginID", "reviewDigest", "text", "isError"]).union(hostFields),
                  value["pluginID"] == .string(binding.pluginID), value["reviewDigest"] == .string(binding.reviewDigest),
                  value["text"]?.stringValue != nil, value["isError"]?.boolValue != nil else { throw AgentPluginWire.invalid }
        }
        return value
    }
}

public struct AgentPluginCatalogRequest: OperationRequest {
    public typealias Response = AgentPluginCatalogResponse
    public static let operation = AppOperation.agentPluginCatalog
    public let sessionID: String
    public init(sessionID: String) { self.sessionID = sessionID }
}
public struct AgentPluginCatalogResponse: Codable, Sendable, Equatable {
    public let instances: [AgentPluginInstance]
    public init(instances: [AgentPluginInstance]) { self.instances = instances }
}
public struct AgentPluginDispatchRequest: OperationRequest {
    public typealias Response = AgentPluginDispatchResponse
    public static let operation = AppOperation.agentPluginDispatch
    public let invocation: AgentPluginInvocation
    public let approvalID: String
    public init(invocation: AgentPluginInvocation, approvalID: String) { self.invocation = invocation; self.approvalID = approvalID }
}
public struct AgentPluginDispatchResponse: Codable, Sendable, Equatable {
    public let resultJSON: String
    public init(resultJSON: String) { self.resultJSON = resultJSON }
}
/// 主应用原生宿主捕获当前实例绑定后产生的纯展示事件，不接受插件声明来源身份。
/// expiresUptime 在首次发布时固定，重复同步只续目录租约，不延长该事件。
public struct AgentPluginPetBubble: Codable, Sendable, Equatable {
    public let binding: AgentPluginBinding
    public let id: UUID
    public let text: String
    public let duration: TimeInterval
    public let expiresUptime: TimeInterval
    public init(binding: AgentPluginBinding, id: UUID = UUID(), text: String, duration: TimeInterval, expiresUptime: TimeInterval) {
        self.binding = binding; self.id = id; self.text = text
        self.duration = duration; self.expiresUptime = expiresUptime
    }
    public func validate() throws {
        try binding.validate()
        guard !text.isEmpty, text.utf16.count <= 160,
              !text.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              duration.isFinite, (0.5 ... 15).contains(duration), expiresUptime.isFinite, expiresUptime >= 0 else {
            throw AgentPluginWire.invalid
        }
    }
}

/// 桌宠菜单仅来自父侧已人工审核的pet.actions目录，binding不能由JS提供。
public struct AgentPluginPetAction: Codable, Sendable, Equatable {
    public let binding: AgentPluginBinding
    public let identifier: String
    public let title: String
    public init(binding: AgentPluginBinding, identifier: String, title: String) {
        self.binding = binding; self.identifier = identifier; self.title = title
    }
    public func validate() throws {
        try binding.validate()
        guard (1 ... 64).contains(identifier.utf8.count), identifier.utf8.allSatisfy({
            (65 ... 90).contains($0) || (97 ... 122).contains($0) || (48 ... 57).contains($0) || [45, 46, 95].contains($0)
        }), !title.isEmpty, title.utf16.count <= 80,
        !title.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { throw AgentPluginWire.invalid }
    }
}
public struct AgentPluginPetClaim: Codable, Sendable, Equatable {
    public let claimID: UUID
    public let action: AgentPluginPetAction
    public let expiresUptime: TimeInterval
    public init(claimID: UUID, action: AgentPluginPetAction, expiresUptime: TimeInterval) {
        self.claimID = claimID; self.action = action; self.expiresUptime = expiresUptime
    }
}
public struct AgentPluginPetReceipt: Codable, Sendable, Equatable {
    public let claim: AgentPluginPetClaim
    public let confirmed: Bool
    public init(claim: AgentPluginPetClaim, confirmed: Bool) { self.claim = claim; self.confirmed = confirmed }
}

/// 只由已经认证的主应用发布内存快照并领取尚未领取的请求，不回放历史事件。
public struct AgentPluginSyncRequest: OperationRequest {
    public typealias Response = AgentPluginSyncResponse
    public static let operation = AppOperation.agentPluginSync
    public let epoch: UUID
    public let sequence: UInt64
    public let instances: [AgentPluginInstance]
    public let petBubble: AgentPluginPetBubble?
    public let petActions: [AgentPluginPetAction]?
    public let petReceipts: [AgentPluginPetReceipt]?
    public init(epoch: UUID, sequence: UInt64, instances: [AgentPluginInstance], petBubble: AgentPluginPetBubble? = nil,
                petActions: [AgentPluginPetAction]? = nil, petReceipts: [AgentPluginPetReceipt]? = nil) {
        self.epoch = epoch; self.sequence = sequence; self.instances = instances; self.petBubble = petBubble
        self.petActions = petActions; self.petReceipts = petReceipts
    }
}
public struct AgentPluginClaim: Codable, Sendable, Equatable {
    public let claimID: UUID
    public let invocation: AgentPluginInvocation
    public let expiresUptime: TimeInterval
    public init(claimID: UUID, invocation: AgentPluginInvocation, expiresUptime: TimeInterval) {
        self.claimID = claimID; self.invocation = invocation; self.expiresUptime = expiresUptime
    }
}
public struct AgentPluginSyncResponse: Codable, Sendable, Equatable {
    public let claims: [AgentPluginClaim]
    public let petClaims: [AgentPluginPetClaim]?
    /// 只报告原邮箱仍在等待的claim，不授予批准；消失即撤销应用的在途执行。
    public let liveClaimIDs: [UUID]?
    public init(claims: [AgentPluginClaim], petClaims: [AgentPluginPetClaim]? = nil, liveClaimIDs: [UUID]? = nil) {
        self.claims = claims; self.petClaims = petClaims; self.liveClaimIDs = liveClaimIDs
    }
}
public struct AgentPluginReplyRequest: OperationRequest {
    public typealias Response = Acknowledged
    public static let operation = AppOperation.agentPluginReply
    public let epoch: UUID
    public let claim: AgentPluginClaim
    public let resultJSON: String?
    public let failure: String?
    public init(epoch: UUID, claim: AgentPluginClaim, resultJSON: String?, failure: String?) {
        self.epoch = epoch; self.claim = claim; self.resultJSON = resultJSON; self.failure = failure
    }
}
public extension ApelinService {
    func agentPluginCatalog(_ request: AgentPluginCatalogRequest) async throws -> AgentPluginCatalogResponse { try await send(request) }
    func agentPluginDispatch(_ request: AgentPluginDispatchRequest) async throws -> AgentPluginDispatchResponse { try await send(request) }
    func agentPluginSync(_ request: AgentPluginSyncRequest) async throws -> AgentPluginSyncResponse { try await send(request) }
    func agentPluginReply(_ request: AgentPluginReplyRequest) async throws -> Acknowledged { try await send(request) }
}

/// 先扫描后解码，限制分配、深度及节点；转义后的重复键同样拒绝。
public enum AgentPluginWire {
    public static let invalid = ApelinError(.badRequest, "插件桥数据无效、来源不符或超出预算。")
    public static func text(_ value: JSONValue) throws -> String { String(decoding: try JSONCoding.encode(value), as: UTF8.self) }
    public static func parse(_ text: String) throws -> JSONValue {
        guard text.utf8.count <= 64 * 1024 else { throw invalid }
        var scanner = Scanner(bytes: Array(text.utf8))
        try scanner.value(0); scanner.space()
        guard scanner.index == scanner.bytes.count else { throw invalid }
        return try JSONCoding.decode(JSONValue.self, from: Data(text.utf8))
    }
    private struct Scanner {
        let bytes: [UInt8]
        var index = 0
        var nodes = 0
        mutating func space() { while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) { index += 1 } }
        mutating func take(_ byte: UInt8) -> Bool {
            space(); guard index < bytes.count, bytes[index] == byte else { return false }; index += 1; return true
        }
        mutating func string() throws -> String {
            space(); let start = index
            guard take(34) else { throw AgentPluginWire.invalid }
            while index < bytes.count {
                let byte = bytes[index]; index += 1
                if byte == 34 { return try JSONCoding.decode(String.self, from: Data(bytes[start ..< index])) }
                if byte == 92 { guard index < bytes.count else { break }; index += 1 }
            }
            throw AgentPluginWire.invalid
        }
        mutating func value(_ depth: Int) throws {
            space(); nodes += 1
            guard depth <= 16, nodes <= 4096, index < bytes.count else { throw AgentPluginWire.invalid }
            if take(123) {
                var keys: Set<String> = []
                if take(125) { return }
                repeat {
                    let key = try string(); nodes += 1
                    guard nodes <= 4096, keys.insert(key).inserted, take(58) else { throw AgentPluginWire.invalid }
                    try value(depth + 1)
                    if take(125) { return }
                } while take(44)
                throw AgentPluginWire.invalid
            }
            if take(91) {
                if take(93) { return }
                repeat { try value(depth + 1); if take(93) { return } } while take(44)
                throw AgentPluginWire.invalid
            }
            if bytes[index] == 34 { _ = try string(); return }
            let start = index
            while index < bytes.count, ![9, 10, 13, 32, 44, 93, 125].contains(bytes[index]) { index += 1 }
            guard index > start else { throw AgentPluginWire.invalid }
        }
    }
}
