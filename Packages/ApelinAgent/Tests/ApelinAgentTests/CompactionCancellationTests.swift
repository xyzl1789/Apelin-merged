@testable import ApelinAgent
import ApelinProtocol
import Foundation
import KWWKAgent
import KWWKAI
import Testing

@Suite("压缩维护锁与取消")
struct CompactionCancellationTests {
    private static let model = Model(
        id: "compaction-cancel-test", api: "faux", provider: "compaction-cancel-test",
        contextWindow: 128_000, maxTokens: 2048,
    )

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func `手动和工具压缩均独占会话且取消不提交摘要`(_ throughTool: Bool) async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let summary = SummaryGate()
        let calls = Requests()
        let session = try await AgentSession(
            configuration: AgentSessionConfiguration(
                project: home.project, provider: .registered(Self.model),
                approval: ApprovalPolicy(mode: .relaxed), dataRoot: home.dataRoot,
                network: NetworkPath { true },
            ),
            backend: MockBackend(), digests: MockDigestLedger(), credentials: DeliveredCredentialSource(),
            stream: { _, _, _ in
                let request = await calls.next()
                if throughTool, request == 1 {
                    let reply = AssistantMessage(
                        content: [.toolCall(ToolCall(
                            id: "compact-1", name: "apelin_conversation_compact",
                            arguments: ["reason": .string("核对压缩取消")],
                        ))],
                        api: Self.model.api, provider: Self.model.provider, model: Self.model.id,
                        usage: Usage(input: 69_000, output: 1000, totalTokens: 70_000),
                        stopReason: .toolUse,
                    )
                    let (stream, out) = AssistantMessageStream.makeStream()
                    out.push(.done(reason: .toolUse, message: reply))
                    out.end(reply)
                    return stream
                }
                // 故意不响应任务取消；生产 NetworkRecovery 仍须及时终止等待。
                await summary.wait()
                throw CancellationError()
            },
        )
        let agent = await session.agent
        var options = try #require(agent.compaction)
        options.config.useNativeCompaction = false
        agent.compaction = options
        let long = String(repeating: "构建日志保留原始上下文。", count: 1200)
        var original: [Message] = []
        for turn in 0 ..< 3 {
            original.append(.user(UserMessage(text: "第\(turn)轮", timestamp: Int64(turn * 2 + 1))))
            original.append(.assistant(AssistantMessage(
                content: [.text(TextContent(text: long))],
                api: Self.model.api, provider: Self.model.provider, model: Self.model.id,
                usage: turn == 2 ? Usage(input: 69_000, output: 1000, totalTokens: 70_000) : Usage(),
                timestamp: Int64(turn * 2 + 2),
            )))
        }
        try await session.log.writeTranscript(original)
        agent.state.messages = original
        if throughTool {
            try await session.prompt("请在下一步压缩")
        } else {
            try await session.compact()
        }
        let entered = await Self.waitUntilEntered(summary)
        guard entered else {
            await summary.release()
            await session.abort()
            await session.close()
            Issue.record("未进入摘要请求，无法验收压缩锁和取消")
            return
        }

        // 手动路径占维护所有权，工具路径占运行所有权；两者都不能插入第二个运行。
        await #expect(throws: ApelinError.self) { try await session.compact() }
        await #expect(throws: AgentError.self) { try await agent.prompt("不应插入压缩中的请求") }
        #expect(await calls.count == (throughTool ? 2 : 1))
        let stopped = await session.abort()
        await summary.release()
        await session.waitForIdle()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !stopped.hasEnded, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(stopped.hasEnded)
        let events = try await session.log.records(afterSeq: 0).map(\.event)
        let results = events.compactMap { event -> AgentCompactionResult? in
            guard case let .compactionFinished(result) = event else { return nil }
            return result
        }
        #expect(results.count == 1)
        #expect(results.first?.outcome == .cancelled)
        #expect(results.first?.summary == nil)
        #expect(events.contains(.compactionStarted))
        #expect(agent.state.messages.filter { original.contains($0) } == original)
        #expect(!agent.state.messages.contains { message in
            guard case let .user(user) = message else { return false }
            return user.source == .compaction
        })
        #expect(try await session.log.readTranscript().filter { original.contains($0) } == original)
        if !throughTool { #expect(agent.state.messages == original) }
        await session.close()
    }

    private static func waitUntilEntered(_ gate: SummaryGate) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await gate.entered), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await gate.entered
    }

    private actor Requests {
        private(set) var count = 0
        func next() -> Int {
            count += 1
            return count
        }
    }

    private actor SummaryGate {
        private(set) var entered = false
        private var released = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            entered = true
            guard !released else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            released = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }
}
