import ApelinCore
import ApelinProtocol
import Foundation

/// 直接链接生产目录映射器；不连接实际宿主，不读取用户插件，也不能替代整机验收。
@main
struct AgentHostOfferCheck {
    static func main() throws {
        var checks = 0
        func require(_ condition: @autoclosure () -> Bool, _ message: String) {
            checks += 1
            precondition(condition(), message)
        }
        func rejects(_ message: String, _ body: () throws -> Void) {
            checks += 1
            do { try body(); preconditionFailure(message) } catch {}
        }
        let manifest = PluginManifest(id: "test.plugin_name", name: "中文测试", version: "1.0")
        let binding = PluginAgentHostBinding(pluginID: manifest.id, version: manifest.version,
            contentDigest: String(repeating: "a", count: 64), instanceID: UUID())
        let schema: JSONValue = .object(["type": .string("object"), "properties": .object([
            "reason": .object(["type": .string("string")]), "message": .object(["type": .string("string")])])])
        let tool = PluginToolDescriptor(pluginID: manifest.id, pluginName: manifest.name,
            name: "same_local_name", description: "完整中文工具", parameters: schema)
        let action = PluginPetAction(pluginID: manifest.id, actionID: "hello", title: "问好", icon: "hand.wave")
        let entry = PluginAgentHostCatalogEntry(binding: binding, tools: [tool],
            hooks: [.beforePrompt, .preToolUse, .postToolUse, .afterTurn], petActions: [action])
        let offer = try PluginAgentHostOffer(entry)
        require(offer.instance.binding.source == .jsHost, "目录必须明确新宿主来源")
        require(offer.instance.binding.reviewDigest == binding.contentDigest, "转接字段只是内容身份，不是旧授权")
        let definitions = try offer.instance.tools()
        require(definitions.count == 1, "保留精确工具目录")
        let name = definitions[0]["name"]!.stringValue!
        require(name.hasPrefix("xyzl_plugin_"), "工具名称不覆盖内置命名空间")
        require(name.utf8.count <= 64, "目录名称符合原批准预算")
        require(definitions[0]["localName"] == .string(tool.name), "原工具名不得丢失")
        require(definitions[0]["parameters"]?["properties"]?["reason"] == nil, "批准理由不能侵占原插件参数")
        require(definitions[0]["parameters"]?["properties"]?["input"] == schema, "原schema完整包在input")
        require(definitions[0]["isReadOnly"] == .bool(false), "插件不能自称免批准只读工具")
        let original: JSONValue = .object(["reason": .string("这是插件原参数"), "message": .string("中文输入")])
        let call = AgentPluginInvocation(sessionID: UUID().uuidString, toolCallID: "call",
            binding: offer.instance.binding, member: name, argumentsJSON: try AgentPluginWire.text(.object(["input": original])))
        let request = try offer.dispatchRequest(call, expiresUptime: 108)
        require(request.binding == binding && request.invocationID == call.requestID, "同一次领取不能重新生成身份")
        require(request.arguments == original, "原reason及中文输入逐字传入插件")
        require(request.meta == .object([:]), "不额外泄露未批准的session、项目或backend")
        require(call.approvalArguments["source"] == .string("jsHost"), "批准完整包含运行时来源")
        require(call.approvalArguments["contentDigest"] == .string(binding.contentDigest), "批准显示真实内容摘要")
        require(offer.petActions.first?.binding == offer.instance.binding, "桌宠动作绑定同一实例")
        let old = AgentPluginBinding(pluginID: "test.plugin", version: "1.0", reviewDigest: binding.contentDigest, instanceID: binding.instanceID)
        require(old.source == nil, "旧记录缺省来源不被升级")
        let decodedLegacy = try JSONCoding.decode(AgentPluginBinding.self, from: JSONCoding.encode(old))
        require(decodedLegacy == old, "旧协议记录保持可读")
        let legacyCall = AgentPluginInvocation(sessionID: call.sessionID, toolCallID: "legacy", binding: old, member: name, argumentsJSON: "{}")
        require(legacyCall.approvalArguments["source"] == nil, "旧批准不能悄悄带新来源")
        rejects("旧来源不得派发给新宿主") { _ = try offer.dispatchRequest(legacyCall, expiresUptime: 108) }
        let nextBinding = PluginAgentHostBinding(pluginID: binding.pluginID, version: binding.version,
            contentDigest: binding.contentDigest, instanceID: UUID())
        let nextOffer = try PluginAgentHostOffer(.init(binding: nextBinding, tools: [tool], hooks: [], petActions: []))
        rejects("同 ID 新代次不能消费旧批准") { _ = try nextOffer.dispatchRequest(call, expiresUptime: 108) }
        let card = PluginChatCard(pluginID: manifest.id, pluginName: manifest.name, title: "中文卡片", html: "<b>完整结果</b>")
        let outcome = PluginToolCallOutcome(text: "完整输出", isError: false, card: card)
        let reply = PluginAgentHostDispatchResponse(invocationID: call.requestID, binding: binding, kind: .tool, tool: outcome)
        let value = try call.result(offer.result(reply, invocation: call))
        let preserved = try JSONCoding.decode(PluginAgentHostDispatchResponse.self, from: JSONCoding.encode(value["upstream"]!))
        require(preserved.tool == outcome, "工具card不能在relay映射时丢失")
        require(value["text"] == .string(outcome.text), "来源工具正文保持一致")
        let changed = PluginAgentHostDispatchResponse(invocationID: call.requestID, binding: nextBinding, kind: .tool, tool: outcome)
        rejects("迟到的其他实例结果必须丢弃") { _ = try offer.result(changed, invocation: call) }
        for event in AgentPluginHook.allCases {
            let invocation = AgentPluginInvocation(sessionID: call.sessionID, toolCallID: "hook-" + event.rawValue,
                binding: offer.instance.binding, member: event.rawValue, hook: event, argumentsJSON: "{}")
            let payload = PluginHookOutcome(blocked: event == .preToolUse, reason: "中文原因",
                modifiedArguments: .object(["changed": .bool(true)]), modifiedOutput: "上游改写输出",
                promptSections: ["第一段", "第二段"], card: card)
            let response = PluginAgentHostDispatchResponse(invocationID: invocation.requestID, binding: binding, kind: .hook, hook: payload)
            let result = try invocation.result(offer.result(response, invocation: invocation))
            let decoded = try JSONCoding.decode(PluginAgentHostDispatchResponse.self, from: JSONCoding.encode(result["upstream"]!))
            require(decoded.hook == payload, "四类hook的完整结果不能在传输时被替换")
            require(result["blocked"] == .bool(event == .preToolUse), "只有PreToolUse可阻断原工具")
            require(result["arguments"] == nil && result["output"] == nil, "插件改写不能伪装原批准输入或真实输出")
        }
        let malformed = PluginToolDescriptor(pluginID: "other.plugin", pluginName: "其他", name: tool.name, description: "x", parameters: schema)
        rejects("外部pluginID工具不能进入本目录") { _ = try PluginAgentHostOffer(.init(binding: binding, tools: [malformed], hooks: [], petActions: [])) }
        rejects("同目录重复工具名失败关闭") { _ = try PluginAgentHostOffer(.init(binding: binding, tools: [tool, tool], hooks: [], petActions: [])) }
        rejects("同目录重复hook失败关闭") { _ = try PluginAgentHostOffer(.init(binding: binding, tools: [], hooks: [.beforePrompt, .beforePrompt], petActions: [])) }
        let bubbleSource = AgentPluginBinding(pluginID: binding.pluginID, version: binding.version,
            reviewDigest: binding.contentDigest, instanceID: binding.instanceID, source: .jsHost)
        let bubble = AgentPluginPetBubble(binding: bubbleSource, text: "主动中文气泡", duration: 15, expiresUptime: 115)
        let bubbleEntry = PluginAgentHostCatalogEntry(binding: binding, tools: entry.tools, hooks: entry.hooks,
            petActions: entry.petActions, petBubble: bubble)
        let bubbleOffer = try PluginAgentHostOffer(bubbleEntry)
        require(bubbleOffer.entry.petBubble == bubble, "目录保留原事件与首次截止时间")
        require(offer.matchesRegistration(bubbleOffer), "纯展示气泡不撤销同一工具或菜单登记")
        require(!offer.matchesRegistration(nextOffer), "不同实例登记始终失效")
        let wrongBubble = AgentPluginPetBubble(binding: old, text: "错误来源", duration: 4, expiresUptime: 104)
        rejects("其他内容身份不能借当前目录发布气泡") {
            _ = try PluginAgentHostOffer(.init(binding: binding, tools: [], hooks: [], petActions: [], petBubble: wrongBubble))
        }
        let invalidBubble = AgentPluginPetBubble(binding: bubbleSource, text: "过长时长", duration: 16, expiresUptime: 116)
        rejects("主动气泡仍受闭合预算限制") {
            _ = try PluginAgentHostOffer(.init(binding: binding, tools: [], hooks: [], petActions: [], petBubble: invalidBubble))
        }
        print("生产Agent宿主目录映射：\(checks)项断言通过；不代表Swift宿主或整机功能验收")
    }
}
