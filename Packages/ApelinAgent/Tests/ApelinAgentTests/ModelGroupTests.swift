@testable import ApelinAgent
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

@Suite("模型组")
struct ModelGroupTests {
    static let a = WorkflowModel(provider: .openAI, model: "a")
    static let b = WorkflowModel(provider: .openAI, model: "b", accountID: AccountIDs.extra(.openAI, 2))

    private final class RequestLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func append(_ value: String) { lock.withLock { entries.append(value) } }
        var values: [String] { lock.withLock { entries } }
    }

    @Test func accountIdentity() throws {
        let data = try JSONEncoder().encode(Self.a)
        #expect(try JSONDecoder().decode(WorkflowModel.self, from: data).accountID == nil)
        var alternate = Self.a
        alternate.accountID = Self.b.accountID
        #expect(Set([Self.a, alternate]).count == 2)
        let encoded = try JSONEncoder().encode(alternate)
        #expect(try JSONDecoder().decode(WorkflowModel.self, from: encoded) == alternate)
    }

    @Test func queuedGroupSnapshot() throws {
        var member = Self.b
        member.parameters = AgentModelParameters(wireAPI: "responses")
        let group = AgentModelGroup(name: "测试组", members: [member, Self.a], strategy: .roundRobin)
        var choice = PendingModelChoice(provider: try ProviderConfiguration.selected(member), accountID: member.accountID)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let legacy = try encoder.encode(choice)
        #expect(try decoder.decode(PendingModelChoice.self, from: legacy).modelGroup == nil)
        choice.modelGroup = group
        let snapshot = try encoder.encode(choice)
        choice.modelGroup?.members.reverse()
        let restored = try decoder.decode(PendingModelChoice.self, from: snapshot)
        #expect(restored.modelGroup == group)
        #expect(restored.modelGroup?.members.first?.parameters?.wireAPI == "responses")
    }

    @Test func schedule() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let first = ModelGroupSchedule(root: home.dataRoot.url)
        let second = ModelGroupSchedule(root: home.dataRoot.url)
        var group = AgentModelGroup(name: "pair", members: [Self.a, Self.b, Self.a], strategy: .roundRobin)
        let now = Date()
        #expect(first.order(group, now: now) == [Self.a, Self.b])
        #expect(second.order(group, now: now) == [Self.b, Self.a])
        group.strategy = .fallback
        second.cool(Self.a, in: group, seconds: 12, now: now)
        #expect(first.order(group, now: now) == [Self.b])
        #expect(first.order(group, now: now.addingTimeInterval(13)) == [Self.a, Self.b])
        let missing = ModelGroupSchedule(root: home.home.appendingPathComponent("missing"))
        #expect(missing.order(group) == [Self.a, Self.b])
    }

    @Test func decisions() {
        for status in [401, 402, 403, 429] {
            let failure = ProviderFailure(message: "failed", httpStatus: status)
            #expect(GroupDecision.decide(failure, always: false, retries: 0, committed: false) == .advance(60))
        }
        let unavailable = ProviderFailure(message: "unavailable", httpStatus: 503)
        for attempt in [0, 1] {
            #expect(GroupDecision.decide(unavailable, always: false, retries: attempt, committed: false) == .retry)
        }
        #expect(GroupDecision.decide(unavailable, always: false, retries: 2, committed: false) == .advance(15))
        #expect(GroupDecision.decide(unavailable, always: true, retries: 0, committed: false) == .advance(15))
        #expect(GroupDecision.decide(unavailable, always: true, retries: 0, committed: true) == .stop)
        for error in [NSURLErrorCancelled, NSURLErrorServerCertificateUntrusted, NSURLErrorClientCertificateRejected] {
            let failure = ProviderFailure(message: "failed", transportDomain: NSURLErrorDomain, transportCode: error)
            #expect(GroupDecision.decide(failure, always: true, retries: 0, committed: false) == .stop)
        }
        let offline = ProviderFailure(message: "offline", transportDomain: NSURLErrorDomain, transportCode: NSURLErrorNotConnectedToInternet)
        #expect(GroupDecision.decide(offline, always: true, retries: 0, committed: false) == .offline)
        let safety = ProviderFailure(message: "content_filter", httpStatus: 403)
        #expect(GroupDecision.decide(safety, always: true, retries: 0, committed: false) == .stop)
    }

    @Test(arguments: [false, true]) func routed(partial: Bool) async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let group = AgentModelGroup(name: "pair", members: [Self.a, Self.b])
        let requests = RequestLog()
        let route = GroupTurn(group: group, schedule: ModelGroupSchedule(root: home.dataRoot.url), network: NetworkPath { true }, resolve: { member in
            ResolvedProvider(model: Model(id: member.model, api: "test", provider: "test"), authResolver: { _, _ in
                ResolvedProviderAuth(token: AccountIDs.resolved(member.accountID, for: member.provider), scheme: .bearer)
            })
        }, send: { model, _, options in
            requests.append(options?.apiKey ?? "missing")
            let (stream, out) = AssistantMessageStream.makeStream()
            var message = AssistantMessage(content: [], api: model.api, provider: model.provider, model: model.id, stopReason: .stop)
            out.push(.start(partial: message))
            if model.id == "a" {
                if partial { out.push(.textDelta(contentIndex: 0, delta: "shown", partial: message)) }
                message.stopReason = .error
                message.failure = ProviderFailure(message: "rate limit", httpStatus: 429)
                out.push(.error(reason: .error, error: message))
            } else {
                out.push(.done(reason: .stop, message: message))
            }
            out.end(message)
            return stream
        })
        let stream = route.stream(Context(), options: StreamOptions(apiKey: "original"))
        for await _ in stream {}
        let final = await stream.result()
        if partial {
            #expect(final.failure?.shouldRetry == false)
            #expect(requests.values == [Self.a.provider.storeID])
        } else {
            #expect(final.model == "b")
            let continuation = route.stream(Context(), options: StreamOptions())
            for await _ in continuation {}
            #expect(requests.values == [Self.a.provider.storeID, AccountIDs.extra(.openAI, 2), AccountIDs.extra(.openAI, 2)])
        }
    }
}
