import enum ApelinCore.JSONCoding
import enum ApelinCore.JSONValue
import ApelinProtocol
import Foundation
import KWWKAgent
import KWWKAI

extension ToolRunner {
    func cancelPluginCalls() { cancelPluginCalls(for: activePluginRunGeneration ?? 0) }

    /// 结束指定代次的插件调用；迟到的旧停止不能撤销新一轮许可。
    func cancelPluginCalls(for generation: UInt64) {
        if let activePluginRunGeneration, generation < activePluginRunGeneration { return }
        guard activePluginRunGeneration != generation || pluginCallsAllowed else { return }
        pluginGeneration &+= 1
        pluginCallsAllowed = false
        activePluginRunGeneration = generation
    }

    func beginPluginCalls() { beginPluginCalls(for: activePluginRunGeneration ?? 0) }

    /// 只允许单调前进的代次；新代次使先前运行的调用令牌失效。
    func beginPluginCalls(for generation: UInt64) {
        if let activePluginRunGeneration {
            guard generation >= activePluginRunGeneration else { return }
            if generation == activePluginRunGeneration {
                // 同一已撤销代次不能再次开放。
                guard pluginCallsAllowed else { return }
                return
            }
        }
        pluginGeneration &+= 1
        activePluginRunGeneration = generation
        pluginCallsAllowed = true
    }
    private func checkPluginGeneration(_ generation: UInt64) throws {
        guard pluginCallsAllowed, generation == pluginGeneration else { throw CancellationError() }
    }
    /// 每个消息边界只接纳通过协议验证、与内置／MCP／扩展均不重名的运行实例。
    func refreshPlugins(excluding reserved: Set<String>) async -> [AgentPluginInstance] {
        do {
            let offered = try await backend.pluginCatalog()
            guard offered.count <= 4 else { throw AgentPluginWire.invalid }
            var names = reserved, ids: Set<String> = []
            for instance in offered {
                guard ids.insert(instance.binding.pluginID).inserted else { throw AgentPluginWire.invalid }
                for tool in try instance.tools() {
                    guard let name = tool["name"]?.stringValue, names.insert(name).inserted,
                          AgentToolName.canonical(name) == nil else { throw AgentPluginWire.invalid }
                }
            }
            pluginInstances = offered
        } catch { pluginInstances = [] }
        return pluginInstances
    }

    nonisolated func pluginTools(_ instances: [AgentPluginInstance]) -> [AgentTool] {
        instances.flatMap { instance in
            ((try? instance.tools()) ?? []).compactMap { definition -> AgentTool? in
                guard let name = definition["name"]?.stringValue, let schema = definition["parameters"],
                      let parameters = try? JSONDecoder().decode(KWWKAI.JSONValue.self, from: JSONCoding.encode(schema)) else { return nil }
                let scope = instance.binding.source == .jsHost
                    ? "由当前已启用的独立 JS 宿主执行，可能使用插件自身已有能力；所有模式仍逐次批准本次输入。这不是内置工具或后续操作的批准。"
                    : "纯计算；所有模式逐次批准，不授予内置工具、屏幕、文件或系统能力。"
                return AgentTool(name: name, label: name,
                    description: (definition["description"]?.stringValue ?? "") + "\n\n来源：JS 插件 " + instance.binding.pluginID
                        + " " + instance.binding.version + "。" + scope,
                    parameters: ToolReason.adding(to: parameters)) { id, args, cancellation, _ in
                        try await Self.untilCancelled(cancellation) {
                            try await self.runPlugin(instance: instance, name: name, callID: id,
                                arguments: ToolReason.removing(from: args), cancellation: cancellation)
                        }
                    }
            }
        }
    }

    private func runPlugin(instance: AgentPluginInstance, name: String, callID: String,
                           arguments: KWWKAI.JSONValue, cancellation: CancellationHandle?) async throws -> AgentToolResult {
        guard currentRunMode != .plan, pluginInstances.contains(instance) else { throw ToolDeniedError(message: "计划模式或旧插件实例不能执行插件工具。") }
        let frozen = arguments.canonicalJSON
        _ = try await pluginHooks(.preToolUse, callID: callID, payload: .object(["tool": .string(name), "arguments": try AgentPluginWire.parse(frozen)]), cancellation: cancellation)
        let invocation = AgentPluginInvocation(sessionID: sessionID, toolCallID: callID, binding: instance.binding, member: name, argumentsJSON: frozen)
        let result = try await approvedPlugin(invocation, cancellation: cancellation)
        let value = try invocation.result(result)
        // 出错仍保留原生来源，不把错误当作可用的成功工具结果。
        guard value["isError"]?.boolValue == false else { throw ToolDeniedError(message: "插件返回错误：" + result) }
        return AgentToolResult(content: [.text(TextContent(text: result))])
    }

    private func approvedPlugin(_ invocation: AgentPluginInvocation, cancellation: CancellationHandle?) async throws -> String {
        guard currentRunMode != .plan else { throw ToolDeniedError(message: "计划模式不运行插件或钩子。") }
        let generation = pluginGeneration
        try checkPluginGeneration(generation)
        try invocation.validate(); try cancellation?.throwIfCancelled(); try Task.checkCancellation()
        let arguments = try JSONDecoder().decode(KWWKAI.JSONValue.self, from: JSONCoding.encode(invocation.approvalArguments))
        let fingerprint = ApprovalFingerprint.make(tool: invocation.approvalTool, arguments: arguments,
            workingDirectory: ".", projectID: project.id, digest: invocation.binding.reviewDigest)
        let request = ApprovalRequest(id: UUID().uuidString, toolCallID: invocation.toolCallID,
            tool: invocation.approvalTool, arguments: arguments.canonicalJSON, workingDirectory: ".", projectID: project.id,
            fingerprint: fingerprint,
            reason: "本次把完整输入交给插件 " + invocation.binding.pluginID + " " + invocation.binding.version
                + (invocation.binding.source == .jsHost
                    ? "；由当前独立 JS 宿主执行，可能使用插件自身已有能力。本次只批准所示实例与输入，不批准原工具、Native 新授权或任何后续操作。"
                    : "；仅批准本实例这一次纯计算，不批准原工具或任何后续操作。"),
            detail: .none, allowsSessionScope: false)
        guard case .approve(.once) = await gate.request(
            request,
            cancellation: cancellation,
            generation: activePluginRunGeneration ?? 0,
        ) else {
            throw ToolDeniedError(message: "用户未逐次批准本插件输入；不会派发、代批或重试。")
        }
        try checkPluginGeneration(generation)
        try cancellation?.throwIfCancelled(); try Task.checkCancellation()
        let response = try await backend.pluginDispatch(.init(invocation: invocation, approvalID: request.id))
        try checkPluginGeneration(generation)
        try cancellation?.throwIfCancelled(); try Task.checkCancellation()
        let value = try invocation.result(response.resultJSON)
        if invocation.binding.source == .jsHost,
           invocation.hook == nil || invocation.hook == .postToolUse,
           let raw = value["upstream"],
           let outcome = try? JSONCoding.decode(PluginAgentHostDispatchResponse.self, from: JSONCoding.encode(raw)),
           let card = outcome.tool?.card ?? outcome.hook?.card {
            // result 已核对调用、实例和卡片所属插件。展示失败不改变原工具结果。
            try? await record?(.pluginCard(card))
            try checkPluginGeneration(generation)
            try cancellation?.throwIfCancelled(); try Task.checkCancellation()
        }
        if invocation.hook != nil { try await record?(.pluginAnnotation(invocation: invocation, resultJSON: response.resultJSON)) }
        return response.resultJSON
    }

    /// 钩子只拿本次显式批准的有界数据，不拿 transcript、图片、附件、审批对象或 backend。
    /// PreToolUse 只能拒绝；没有任何路径接收新 arguments，也不会传入原工具的 evidence。
    func pluginHooks(_ hook: AgentPluginHook, callID: String, payload: ApelinCore.JSONValue,
                     cancellation: CancellationHandle? = nil) async throws -> [String] {
        guard currentRunMode != .plan else { return [] }
        let generation = pluginGeneration
        try checkPluginGeneration(generation)
        let selected = pluginInstances.filter { $0.hooks.contains(hook) }
        guard !selected.isEmpty else { return [] }
        let frozen = try AgentPluginWire.text(payload)
        var notes: [String] = []
        for instance in selected {
            try checkPluginGeneration(generation)
            let invocation = AgentPluginInvocation(sessionID: sessionID, toolCallID: callID, binding: instance.binding,
                member: hook.rawValue, hook: hook, argumentsJSON: frozen)
            let result = try await approvedPlugin(invocation, cancellation: cancellation)
            let value = try invocation.result(result)
            if value["blocked"]?.boolValue == true { throw ToolDeniedError(message: "插件已阻断本工具；未授予原工具审批。来源结果：" + result) }
            notes.append(result)
        }
        return notes
    }

    func pluginBeforeTool(name: String, callID: String, arguments: KWWKAI.JSONValue,
                          cancellation: CancellationHandle?) async throws {
        // 凭据保存只到原宿主 keychain；不能因插件钩子进入事件、日志或第三方 JS。
        guard AgentToolName.canonical(name) != .gitSaveCredential else { return }
        guard pluginInstances.contains(where: { $0.hooks.contains(.preToolUse) }) else { return }
        _ = try await pluginHooks(.preToolUse, callID: callID,
            payload: .object(["tool": .string(name), "arguments": try AgentPluginWire.parse(arguments.canonicalJSON)]), cancellation: cancellation)
    }

    /// PostToolUse 只记独立来源事件；取消、拒绝或失败不能抹去已经发生的真实结果。
    func pluginPostTool(name: String, callID: String, arguments: KWWKAI.JSONValue, result: AgentToolResult,
                        isError: Bool, cancellation: CancellationHandle? = nil) async {
        guard AgentToolName.canonical(name) != .gitSaveCredential else { return }
        guard currentRunMode != .plan, pluginInstances.contains(where: { $0.hooks.contains(.postToolUse) }) else { return }
        let text = result.content.compactMap { block -> String? in
            if case let .text(value) = block { return String(value.text.prefix(8000)) }; return nil
        }.joined(separator: "\n")
        do {
            _ = try await pluginHooks(.postToolUse, callID: callID,
                payload: .object(["tool": .string(name), "arguments": try AgentPluginWire.parse(arguments.canonicalJSON),
                    "outputExcerpt": .string(String(text.prefix(8000))), "isExcerpt": .bool(true), "isError": .bool(isError)]), cancellation: cancellation)
        } catch {
            try? await record?(.pluginDiagnostic(message: "原调用已结束，插件后置附注未取得；真实工具结果保持原样。"))
        }
    }
}
