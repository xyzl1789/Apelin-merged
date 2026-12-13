import ApelinCore
import ApelinProtocol
import CryptoKit
import Foundation

/// 将新宿主的纯数据目录接入原 relay，不读取旧审核文件、不持有批准对象、不启动宿主。
struct PluginAgentHostOffer: Sendable {
    let entry: PluginAgentHostCatalogEntry
    let instance: AgentPluginInstance
    let localNames: [String: String]

    init(_ entry: PluginAgentHostCatalogEntry) throws {
        try entry.binding.validate()
        guard entry.tools.count <= 32, entry.hooks.count <= 4, Set(entry.hooks).count == entry.hooks.count,
              entry.petActions.count <= 4 else { throw AgentPluginWire.invalid }
        let binding = AgentPluginBinding(pluginID: entry.binding.pluginID, version: entry.binding.version,
            reviewDigest: entry.binding.contentDigest, instanceID: entry.binding.instanceID, source: .jsHost)
        var names: [String: String] = [:]
        var definitions: [JSONValue] = []
        var members: Set<String> = []
        for tool in entry.tools {
            guard tool.pluginID == binding.pluginID, !tool.name.isEmpty, tool.name.utf8.count <= 256,
                  members.insert(tool.name).inserted, tool.description.utf8.count <= 2048,
                  tool.parameters["type"] == .string("object") else { throw AgentPluginWire.invalid }
            let identity = Data((binding.pluginID + "\0" + tool.name).utf8)
            let suffix = SHA256.hash(data: identity).prefix(20).map { String(format: "%02x", $0) }.joined()
            let name = "xyzl_plugin_" + suffix
            guard names.updateValue(tool.name, forKey: name) == nil else { throw AgentPluginWire.invalid }
            // 原插件可声明 reason 字段；包在 input 中，不让原 Runner 的批准理由移除它。
            let schema: JSONValue = .object(["type": .string("object"),
                "properties": .object(["input": tool.parameters]), "required": .array([.string("input")]),
                "additionalProperties": .bool(false)])
            definitions.append(.object(["name": .string(name), "localName": .string(tool.name),
                "pluginID": .string(binding.pluginID), "reviewDigest": .string(binding.reviewDigest),
                "description": .string(tool.description), "parameters": schema, "isReadOnly": .bool(false)]))
        }
        var hooks: [AgentPluginHook] = []
        for event in entry.hooks {
            guard let hook = AgentPluginHook(rawValue: event.rawValue) else { throw AgentPluginWire.invalid }
            hooks.append(hook)
        }
        let instance = AgentPluginInstance(binding: binding, toolsJSON: try AgentPluginWire.text(.array(definitions)), hooks: hooks)
        _ = try instance.tools()
        var actionIDs: Set<String> = []
        for action in entry.petActions {
            guard action.pluginID == binding.pluginID, actionIDs.insert(action.actionID).inserted else { throw AgentPluginWire.invalid }
            try AgentPluginPetAction(binding: binding, identifier: action.actionID, title: action.title).validate()
        }
        if let event = entry.petBubble {
            try event.validate()
            guard event.binding == binding else { throw AgentPluginWire.invalid }
        }
        self.entry = entry
        self.instance = instance
        self.localNames = names
    }

    /// 展示事件变化不撤销尚未变化的工具／动作目录；实例及成员变化仍精确失效。
    func matchesRegistration(_ other: PluginAgentHostOffer) -> Bool {
        entry.binding == other.entry.binding && entry.tools == other.entry.tools &&
            entry.hooks == other.entry.hooks && entry.petActions == other.entry.petActions
    }

    var petActions: [AgentPluginPetAction] {
        entry.petActions.map { AgentPluginPetAction(binding: instance.binding, identifier: $0.actionID, title: $0.title) }
    }

    func dispatchRequest(_ invocation: AgentPluginInvocation, expiresUptime: TimeInterval) throws -> PluginAgentHostDispatchRequest {
        try invocation.validate()
        guard try instance.contains(invocation) else { throw AgentPluginWire.invalid }
        let arguments = try AgentPluginWire.parse(invocation.argumentsJSON)
        if let event = invocation.hook {
            return PluginAgentHostDispatchRequest(invocationID: invocation.requestID, binding: entry.binding,
                kind: .hook, member: event.rawValue, arguments: arguments, expiresUptime: expiresUptime)
        }
        guard let name = localNames[invocation.member], case let .object(fields) = arguments,
              Set(fields.keys) == ["input"], let input = fields["input"], case .object = input else { throw AgentPluginWire.invalid }
        // 不额外向插件泄露未列入本次输入的 project/session/backend 或审批凭据。
        return PluginAgentHostDispatchRequest(invocationID: invocation.requestID, binding: entry.binding,
            kind: .tool, member: name, arguments: input, expiresUptime: expiresUptime)
    }

    func result(_ response: PluginAgentHostDispatchResponse, invocation: AgentPluginInvocation) throws -> String {
        guard invocation.binding == instance.binding, response.binding == entry.binding,
              response.invocationID == invocation.requestID else { throw AgentPluginWire.invalid }
        var fields: [String: JSONValue] = ["source": .string("jsHost"), "contentDigest": .string(entry.binding.contentDigest),
            "upstream": try JSONCoding.decode(JSONValue.self, from: JSONCoding.encode(response))]
        if let event = invocation.hook {
            guard response.kind == .hook, let outcome = response.hook else { throw AgentPluginWire.invalid }
            let blocked = event == .preToolUse && outcome.blocked
            var value: [String: JSONValue] = [:]
            switch event {
            case .preToolUse:
                value["block"] = .bool(blocked)
                if let reason = outcome.reason { value["reason"] = .string(reason) }
            case .beforePrompt:
                if !outcome.promptSections.isEmpty { value["prompt"] = .string(outcome.promptSections.joined(separator: "\n")) }
            case .postToolUse, .afterTurn:
                if !outcome.promptSections.isEmpty { value["note"] = .string(outcome.promptSections.joined(separator: "\n")) }
            }
            fields["blocked"] = .bool(blocked)
            fields["annotations"] = .array(value.isEmpty ? [] : [.object([
                "pluginID": .string(instance.binding.pluginID), "reviewDigest": .string(instance.binding.reviewDigest),
                "event": .string(event.rawValue), "value": .object(value)])])
        } else {
            guard response.kind == .tool, let outcome = response.tool else { throw AgentPluginWire.invalid }
            fields["pluginID"] = .string(instance.binding.pluginID)
            fields["reviewDigest"] = .string(instance.binding.reviewDigest)
            fields["text"] = .string(outcome.text)
            fields["isError"] = .bool(outcome.isError)
        }
        // card、改写结果仍在 upstream 原样携带；此处绝不改写内置调用或伪报原生卡片已渲染。
        let text = try AgentPluginWire.text(.object(fields))
        _ = try invocation.result(text)
        return text
    }
}
