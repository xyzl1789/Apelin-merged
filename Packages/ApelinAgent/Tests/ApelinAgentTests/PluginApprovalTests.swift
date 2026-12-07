@testable import ApelinAgent
import struct ApelinProtocol.AgentPluginInstance
import struct ApelinProtocol.AgentPluginBinding
import struct ApelinProtocol.AgentPluginInvocation
import enum ApelinProtocol.AgentPluginHook
import enum ApelinProtocol.AgentToolName
import Foundation
import KWWKAgent
import KWWKAI
import Testing

@Suite("插件原会话逐次审批", .timeLimit(.minutes(1)))
struct PluginApprovalTests {
    private func instance(hooks: [AgentPluginHook] = []) -> AgentPluginInstance {
        let binding = AgentPluginBinding(pluginID: "test.plugin", version: "1", reviewDigest: String(repeating: "a", count: 64), instanceID: UUID())
        let tools = "[{\"name\":\"xyzl_plugin_0123456789abcdef_echo\",\"localName\":\"echo\",\"pluginID\":\"test.plugin\",\"reviewDigest\":\"" + binding.reviewDigest
            + "\",\"description\":\"合成工具\",\"parameters\":{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"integer\"}}},\"isReadOnly\":false}]"
        return .init(binding: binding, toolsJSON: tools, hooks: hooks)
    }
    private func answer(_ gate: ApprovalGate, _ decision: ApprovalDecision) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                for request in await gate.pending { try? await gate.resolve(request.id, decision: decision) }
                do { try await Task.sleep(for: .milliseconds(1)) } catch { return }
            }
        }
    }
    @Test
    func allModesAskOncePerExactInputAndNeverRememberPluginGrant() async throws {
        for mode in [ApprovalMode.relaxed, .confirm, .full] {
            let h = try DigestApprovalTests.Harness(mode: mode)
            defer { h.home.remove() }
            let offered = instance()
            await h.backend.offerPlugins([offered])
            let plugins = await h.runner.refreshPlugins(excluding: [])
            let tool = try #require(h.runner.pluginTools(plugins).first)
            let answering = answer(h.gate, .approve(.once)); defer { answering.cancel() }
            for n in [1, 1, 2] { _ = try await tool.execute("plugin-\(n)", ["x": .int(n)], nil, nil) }
            let asked = await h.events.events.compactMap { event -> ApprovalRequest? in
                if case let .approvalRequested(request) = event { return request }; return nil
            }
            #expect(asked.count == 3)
            #expect(asked.allSatisfy { !$0.allowsSessionScope })
            #expect(Set(asked.map(\.fingerprint)).count == 3)
            let dispatched = await h.backend.pluginDispatched
            #expect(dispatched.count == 3)
            #expect(dispatched.allSatisfy { $0.invocation.sessionID == h.runner.sessionID && $0.invocation.binding == offered.binding })
            #expect(dispatched.map(\.approvalID) == asked.map(\.id))
            #expect(await h.backend.calls.isEmpty)
        }
    }
    @Test
    func deniedHookNeverRunsAndPlanDoesNotAsk() async throws {
        let h = try DigestApprovalTests.Harness(mode: .full)
        defer { h.home.remove() }
        await h.backend.offerPlugins([instance(hooks: [.preToolUse])])
        _ = await h.runner.refreshPlugins(excluding: [])
        await h.runner.setRunMode(.plan)
        let none = try await h.runner.pluginHooks(.preToolUse, callID: "plan", payload: .object([:]))
        #expect(none.isEmpty)
        #expect(await h.gate.pending.isEmpty)
        await h.runner.setRunMode(.build)
        let answering = answer(h.gate, .deny(reason: "合成拒绝")); defer { answering.cancel() }
        await #expect(throws: ToolDeniedError.self) {
            _ = try await h.runner.run(.local(.fileCreate), toolCallID: "original", arguments: ["path": "not-created", "content": "x"], cancellation: nil, mcp: nil)
        }
        #expect(!FileManager.default.fileExists(atPath: h.home.projectURL.appendingPathComponent("not-created").path))
        #expect(await h.backend.pluginDispatched.isEmpty)
    }
    @Test
    func hookBlockCannotBecomeOriginalToolApproval() async throws {
        let h = try DigestApprovalTests.Harness(mode: .full)
        defer { h.home.remove() }
        await h.backend.offerPlugins([instance(hooks: [.preToolUse])], blocksPreHook: true)
        _ = await h.runner.refreshPlugins(excluding: [])
        let answering = answer(h.gate, .approve(.once)); defer { answering.cancel() }
        await #expect(throws: ToolDeniedError.self) {
            _ = try await h.runner.run(.local(.fileCreate), toolCallID: "blocked", arguments: ["path": "blocked", "content": "x"], cancellation: nil, mcp: nil)
        }
        #expect(!FileManager.default.fileExists(atPath: h.home.projectURL.appendingPathComponent("blocked").path))
        #expect(await h.backend.pluginDispatched.count == 1)
        #expect(await h.backend.calls.isEmpty)
    }
    @Test
    func stopDuringPromptHookCannotOpenAnotherApproval() async throws {
        let h = try DigestApprovalTests.Harness(mode: .full)
        defer { h.home.remove() }
        await h.backend.offerPlugins([instance(hooks: [.beforePrompt])])
        _ = await h.runner.refreshPlugins(excluding: [])
        let work = Task { try await h.runner.pluginHooks(.beforePrompt, callID: "prompt", payload: .object(["text": .string("合成输入")])) }
        var arrived = false
        for _ in 0 ..< 1000 {
            if await !h.gate.pending.isEmpty { arrived = true; break }; await Task.yield()
        }
        #expect(arrived)
        await h.runner.cancelPluginCalls()
        await h.gate.cancelAll(reason: "合成停止")
        do { _ = try await work.value; Issue.record("停止不能取得插件结果") } catch {}
        await #expect(throws: CancellationError.self) {
            _ = try await h.runner.pluginHooks(.beforePrompt, callID: "late", payload: .object([:]))
        }
        #expect(await h.gate.pending.isEmpty)
        #expect(await h.backend.pluginDispatched.isEmpty)
    }
    @Test
    func anOldStopCancelsOnlyItsOwnApprovalGeneration() async throws {
        let gate = ApprovalGate { _ in }
        func approval(_ id: String) -> ApprovalRequest {
            ApprovalRequest(
                id: id, toolCallID: "call-\(id)", tool: "file_read", arguments: "{}",
                workingDirectory: ".", projectID: "project", fingerprint: id,
                reason: "合成审批", detail: .none, allowsSessionScope: false,
            )
        }
        let old = Task { await gate.request(approval("old"), cancellation: nil, generation: 2) }
        while await gate.pending.isEmpty { await Task.yield() }
        let replacement = Task { await gate.request(approval("replacement"), cancellation: nil, generation: 4) }
        while await gate.pending.count < 2 { await Task.yield() }
        await gate.cancelAll(reason: "旧运行停止", generation: 2)
        let oldDecision = await old.value
        guard case .deny(let reason) = oldDecision else { Issue.record("旧审批应被拒绝"); return }
        #expect(reason == "旧运行停止")
        #expect(await gate.pending.map(\.id) == ["replacement"], "新运行的审批继续等待用户")
        await gate.cancelAll(reason: "测试结束", generation: 4)
        _ = await replacement.value
    }

    @Test
    func anOldStopCannotDisablePluginsForTheReplacementRun() async throws {
        let h = try DigestApprovalTests.Harness(mode: .full)
        defer { h.home.remove() }
        await h.backend.offerPlugins([instance(hooks: [.beforePrompt])])
        _ = await h.runner.refreshPlugins(excluding: [])
        await h.runner.beginPluginCalls(for: 2)
        let oldToken = await h.runner.pluginGeneration
        let oldCall = Task {
            try await h.runner.pluginHooks(.beforePrompt, callID: "old", payload: .object([:]))
        }
        for _ in 0 ..< 1000 {
            if await !h.gate.pending.isEmpty { break }
            await Task.yield()
        }
        let pending = await h.gate.pending
        let request = try #require(pending.first)

        await h.runner.beginPluginCalls(for: 4)
        #expect(await h.runner.pluginGeneration != oldToken, "新代次必须立刻撤销旧调用令牌")
        try await h.gate.resolve(request.id, decision: .approve(.once))
        await #expect(throws: CancellationError.self) { _ = try await oldCall.value }
        #expect(await h.backend.pluginDispatched.isEmpty, "旧调用不能在新运行许可下派发")

        await h.runner.cancelPluginCalls(for: 2)
        await h.runner.beginPluginCalls(for: 2)
        #expect(await h.runner.activePluginRunGeneration == 4, "迟到的旧停止或旧启动不能倒退代次")
        #expect(await h.runner.pluginCallsAllowed, "迟到的旧停止不能关闭新轮次的插件边界")
        await h.runner.cancelPluginCalls(for: 4)
        #expect(await !h.runner.pluginCallsAllowed, "当前轮次的停止仍会关闭其插件边界")
    }

    @Test
    func postHookKeepsActualSuccessOrErrorAsData() async throws {
        let h = try DigestApprovalTests.Harness(mode: .full)
        defer { h.home.remove() }
        await h.backend.offerPlugins([instance(hooks: [.postToolUse])])
        _ = await h.runner.refreshPlugins(excluding: [])
        let answering = answer(h.gate, .approve(.once)); defer { answering.cancel() }
        for isError in [false, true] {
            let original = AgentToolResult(content: [.text(TextContent(text: "原始结果"))])
            await h.runner.pluginPostTool(name: "file_read", callID: "post-\(isError)", arguments: ["path": "a"], result: original, isError: isError)
            #expect(original.content.count == 1)
        }
        let calls = await h.backend.pluginDispatched
        #expect(calls.count == 2)
        #expect(calls.first?.invocation.argumentsJSON.contains("\"isError\":false") == true)
        #expect(calls.last?.invocation.argumentsJSON.contains("\"isError\":true") == true)
        #expect(await h.backend.calls.isEmpty)
    }
    @Test
    func oldToolClosureCannotExecuteNewInstanceWithSameID() async throws {
        let h = try DigestApprovalTests.Harness(mode: .full)
        defer { h.home.remove() }
        await h.backend.offerPlugins([instance()])
        let plugins = await h.runner.refreshPlugins(excluding: [])
        let old = try #require(h.runner.pluginTools(plugins).first)
        await h.backend.offerPlugins([instance()])
        _ = await h.runner.refreshPlugins(excluding: [])
        await #expect(throws: ToolDeniedError.self) { _ = try await old.execute("old", [:], nil, nil) }
        #expect(await h.backend.pluginDispatched.isEmpty)
        #expect(await h.gate.pending.isEmpty)
    }
}
