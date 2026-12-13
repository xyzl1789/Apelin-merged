@testable import ApelinAgent
import ApelinProtocol
import Foundation
import KWWKAgent
import KWWKAI
import Testing

@Suite("提供商用量锚点与上下文计数")
struct ContextUsageTests {
    private static let model = Model(
        id: "context-usage-test", api: "faux", provider: "context-usage-test",
        contextWindow: 100_000, maxTokens: 1024,
    )

    private static func reply(
        usage: Usage = Usage(),
        stopReason: StopReason = .stop,
        timestamp: Int64 = 100,
    ) -> AssistantMessage {
        AssistantMessage(
            content: [.text(TextContent(text: "计数回复"))],
            api: model.api, provider: model.provider, model: model.id,
            usage: usage, stopReason: stopReason, timestamp: timestamp,
        )
    }

    @Test
    func `有效提供商用量加后续消息估算而非整段高估阻止提前压缩`() {
        // 故意让整段本地估算超过 75%，提供商却只报告 8000 token。
        // totalTokens 不完整时仍须计入输入、输出和缓存分量，reasoning 不重复相加。
        let anchor = Self.reply(usage: Usage(
            input: 1200, output: 300, cacheRead: 6000, cacheWrite: 500,
            reasoning: 200, totalTokens: 2000,
        ))
        let tail: [Message] = [
            .toolResult(ToolResultMessage(
                toolCallId: "list-1", toolName: "file_list",
                content: [.text(TextContent(text: String(repeating: "a", count: 800)))],
            )),
            .user(UserMessage(text: "继续核对计数", timestamp: 101)),
        ]
        let history: [Message] = [
            .user(UserMessage(text: String(repeating: "a", count: 400_000), timestamp: 1)),
            .assistant(anchor),
        ] + tail
        let appended = AgentContextCompactor.currentUsage(messages: tail, model: Self.model).tokens
        let expected = 8000 + appended
        let measured = AgentContextCompactor.currentUsage(messages: history, model: Self.model)
        #expect(measured.tokens == expected)
        #expect(measured.tokens > 8000)
        #expect(measured.window == Self.model.contextWindow)

        let context = AgentContext(
            systemPrompt: String(repeating: "s", count: 80_000), messages: history, tools: [],
        )
        #expect(AgentContextCompactor.currentUsage(context: context, model: Self.model).tokens == expected)
        #expect(!AgentContextCompactor.shouldCompact(messages: history, model: Self.model, threshold: 0.75))
        #expect(!AgentContextCompactor.shouldCompact(context: context, model: Self.model, threshold: 0.75))

        var unreported = anchor
        unreported.usage = Usage()
        let withoutAnchor = [history[0], Message.assistant(unreported)] + tail
        let local = AgentContextCompactor.currentUsage(messages: withoutAnchor, model: Self.model)
        #expect(local.tokens > 75_000, "对照组必须真正在旧整段估算下触发压缩")
        #expect(AgentContextCompactor.shouldCompact(messages: withoutAnchor, model: Self.model, threshold: 0.75))
    }

    @Test(arguments: [74_999, 75_000])
    func `自动压缩仍以提供商计数的百分之七十五为边界`(_ tokens: Int) {
        let anchor = Self.reply(usage: Usage(input: tokens))
        let messages = [Message.assistant(anchor)]
        #expect(AgentContextCompactor.currentUsage(messages: messages, model: Self.model).tokens == tokens)
        #expect(AgentContextCompactor.shouldCompact(
            messages: messages, model: Self.model, threshold: AgentContextBudget.automaticCompaction,
        ) == (tokens >= 75_000))
    }

    @Test
    func `最新有效锚点取代旧用量且较大totalTokens不丢失`() {
        let first = Self.reply(usage: Usage(input: 60_000), timestamp: 10)
        let latest = Self.reply(usage: Usage(input: 900, output: 100, totalTokens: 3000), timestamp: 20)
        let messages: [Message] = [
            .assistant(first), .user(UserMessage(text: "第二轮", timestamp: 11)), .assistant(latest),
        ]
        #expect(AgentContextCompactor.currentUsage(messages: messages, model: Self.model).tokens == 3000)
        #expect(!AgentContextCompactor.shouldCompact(messages: messages, model: Self.model, threshold: 0.75))
    }

    @Test(arguments: [StopReason.error, .aborted])
    func `失败或取消回复的用量不能覆盖上次有效锚点`(_ reason: StopReason) {
        let anchor = Self.reply(usage: Usage(input: 2000), timestamp: 10)
        let invalid = Message.assistant(Self.reply(usage: Usage(input: 90_000), stopReason: reason, timestamp: 11))
        let trailing = AgentContextCompactor.currentUsage(messages: [invalid], model: Self.model).tokens
        let measured = AgentContextCompactor.currentUsage(messages: [.assistant(anchor), invalid], model: Self.model)
        #expect(measured.tokens == 2000 + trailing)
        #expect(measured.tokens < 90_000)
    }

    @Test
    func `无有效锚点时完整估算且不采用其他模型供应商或压缩前用量`() {
        let user = Message.user(UserMessage(text: String(repeating: "a", count: 800), timestamp: 1))
        let baseline = Self.reply()
        let expected = AgentContextCompactor.currentUsage(messages: [user, .assistant(baseline)], model: Self.model)
        var otherModel = Self.reply(usage: Usage(input: 90_000))
        otherModel.model = "other-model"
        var otherProvider = Self.reply(usage: Usage(input: 90_000))
        otherProvider.provider = "other-provider"
        for invalid in [otherModel, otherProvider] {
            let measured = AgentContextCompactor.currentUsage(messages: [user, .assistant(invalid)], model: Self.model)
            #expect(measured == expected)
        }
        let context = AgentContext(systemPrompt: String(repeating: "s", count: 400), messages: [user], tools: [])
        #expect(AgentContextCompactor.currentUsage(context: context, model: Self.model).tokens
            > AgentContextCompactor.currentUsage(messages: [user], model: Self.model).tokens)

        let recap = Message.user(UserMessage(text: "已压缩摘要", timestamp: 200, source: .compaction))
        let retained = Self.reply(usage: Usage(input: 90_000), timestamp: 100)
        let compacted = AgentContextCompactor.currentUsage(messages: [recap, .assistant(retained)], model: Self.model)
        #expect(compacted.tokens < 1000, "压缩前保留尾段的用量不能成为新上下文锚点")
        let refreshed = Self.reply(usage: Usage(input: 4000), timestamp: 201)
        #expect(AgentContextCompactor.currentUsage(messages: [recap, .assistant(retained), .assistant(refreshed)], model: Self.model).tokens == 4000)
    }

    @Test(.timeLimit(.minutes(1)))
    func `会话计数事件和真实预检沿用提供商锚点而不误发摘要请求`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let seen = Requests()
        let session = try await AgentSession(
            configuration: AgentSessionConfiguration(
                project: home.project, provider: .registered(Self.model),
                approval: ApprovalPolicy(mode: .relaxed), dataRoot: home.dataRoot,
                network: NetworkPath { true },
            ),
            backend: MockBackend(), digests: MockDigestLedger(), credentials: DeliveredCredentialSource(),
            stream: { _, context, _ in
                await seen.append(context)
                // 不经 Faux 的自动 usage 覆写，模拟真正供应商报告的小用量。
                let reply = Self.reply(usage: Usage(input: 8500, output: 500, totalTokens: 9000), timestamp: 200)
                let (stream, out) = AssistantMessageStream.makeStream()
                out.push(.done(reason: .stop, message: reply))
                out.end(reply)
                return stream
            },
        )
        let large = String(repeating: "a", count: 400_000)
        let original: [Message] = [
            .user(UserMessage(text: large, timestamp: 1)),
            .assistant(Self.reply(timestamp: 2)),
            .user(UserMessage(text: "供应商已处理前文", timestamp: 3)),
            .assistant(Self.reply(usage: Usage(input: 7500, output: 500, totalTokens: 8000))),
        ]
        try await session.log.writeTranscript(original)
        let agent = await session.agent
        agent.state.messages = original
        #expect(await session.requestUsage.tokens == 8000)
        let options = try #require(agent.compaction)
        #expect(options.threshold == 0.75 && options.preflight)
        #expect(!options.coldCacheOnWake && options.postRun == nil && options.idle == nil)
        #expect(AgentContextBudget.suggestions.first == 50)
        var note = ContextNote()
        #expect(note.note(percent: 49) == nil)
        #expect(note.note(percent: 50) != nil)

        try await session.prompt("继续核对计数")
        await session.waitForIdle()
        let requests = await seen.contexts
        #expect(requests.count == 1, "不应因整段估算偏大而增加摘要请求")
        #expect(requests.first?.messages.contains(.user(UserMessage(text: large, timestamp: 1))) == true)
        #expect(await session.requestUsage.tokens == 9000)
        let events = try await session.log.records(afterSeq: 0).map(\.event)
        #expect(events.contains(.contextUsage(tokens: 9000, window: Self.model.contextWindow)))
        #expect(events.last == .finished(reason: .completed))
        #expect(!events.contains(.compactionStarted))
        await session.close()
    }

    private actor Requests {
        private(set) var contexts: [Context] = []
        func append(_ context: Context) { contexts.append(context) }
    }
}
