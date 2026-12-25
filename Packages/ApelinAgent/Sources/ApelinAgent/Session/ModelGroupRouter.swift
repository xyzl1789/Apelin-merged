import ApelinProtocol
import Foundation
import KWWKAI
import KWWKAgent

/// The model on the Agent before a group has made a request. Opening a chat must
/// neither spend a round-robin slot nor require the first member to be signed in.
extension AgentModelGroup {
    func preview() throws -> Model {
        guard let first = members.first, !id.isEmpty, members.allSatisfy({ !$0.model.isEmpty }) else {
            throw ApelinError(.badRequest, "模型组无效")
        }
        for member in members { _ = try ProviderConfiguration.selected(member) }
        return Model(id: first.model, api: "group-local", provider: first.provider.rawValue, baseURL: "", reasoning: true, input: [.text, .image])
    }
}

enum GroupDecision: Equatable {
    case stop, offline, retry, advance(TimeInterval)

    static func decide(_ failure: ProviderFailure, always: Bool, retries: Int, committed: Bool) -> Self {
        guard !committed, failure.category != .cancelled, failure.category != .refusal else { return .stop }
        let code = failure.transportCode ?? 0
        guard code != NSURLErrorCancelled, !(-1206 ... -1201).contains(code), code != -1207 else { return .stop }
        if [NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff].contains(code) { return .offline }
        let text = [failure.rawStopReason, failure.providerCode, failure.message, failure.upstreamMessage].compactMap { $0 }.joined(separator: " ").lowercased()
        if ["content_filter", "content filter", "safety", "refusal", "content policy", "content_policy", "moderation", "certificate", "内容安全", "内容审核", "证书"].contains(where: text.contains) { return .stop }
        if SpentAllowance.isSpent(failure) || [401, 402, 403, 429].contains(failure.httpStatus ?? 0) || [.authentication, .quota, .rateLimit].contains(failure.category) { return .advance(60) }
        if always { return .advance(15) }
        if (500 ... 599).contains(failure.httpStatus ?? 0) || failure.httpStatus == 408 || [.transport, .timeout, .server].contains(failure.category) || NetworkRecovery.isFailedHandshake(failure) {
            return retries < 2 ? .retry : .advance(15)
        }
        return .stop
    }
}

/// StreamFn is immutable on Agent. Swap the turn, not the Agent or its tool queue.
final class ModelGroupRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var turn: GroupTurn?

    func install(_ value: GroupTurn?) { lock.withLock { turn = value } }
    var current: GroupTurn? { lock.withLock { turn } }

    func stream(ordinary: @escaping StreamFn) -> StreamFn {
        { [self] model, context, options in
            guard let route = current else { return try await ordinary(model, context, options) }
            return route.stream(context, options: options ?? StreamOptions())
        }
    }
}

/// One commitment gate spans every provider call in this turn, including tool continuations.
final class GroupTurn: @unchecked Sendable {
    typealias Resolve = @Sendable (WorkflowModel) async throws -> ResolvedProvider
    let group: AgentModelGroup
    let schedule: ModelGroupSchedule
    let network: NetworkPath
    private let resolve: Resolve
    private let send: StreamFn
    private let notify: @Sendable (NetworkRecovery.Wait) async -> Void
    private let selected: @Sendable (WorkflowModel, Model) -> Void
    private let lock = NSLock()
    private var committed = false
    private var active: UUID?
    private var choice: (WorkflowModel, ResolvedProvider)?
    var used: ResolvedProvider? { lock.withLock { choice?.1 } }
    var member: WorkflowModel? { lock.withLock { choice?.0 } }

    init(group: AgentModelGroup, schedule: ModelGroupSchedule, network: NetworkPath,
         resolve: @escaping Resolve, send: @escaping StreamFn = { model, context, options in
             var context = context
             context.messages = TransformMessages.downgradeUnsupportedImages(context.messages, model: model)
             return try await KWWKAI.stream(model: model, context: context, options: options)
         }, notify: @escaping @Sendable (NetworkRecovery.Wait) async -> Void = { _ in },
         selected: @escaping @Sendable (WorkflowModel, Model) -> Void = { _, _ in }) {
        self.group = group; self.schedule = schedule; self.network = network
        self.resolve = resolve; self.send = send; self.notify = notify; self.selected = selected
    }

    func stream(_ context: Context, options: StreamOptions) -> AssistantMessageStream {
        let (stream, out) = AssistantMessageStream.makeStream()
        Task { await relay(context, options: options, out: out) }
        return stream
    }

    private func waitForRoute(_ cancellation: CancellationHandle?) async throws {
        guard !network.isSatisfied() else { return }
        await notify(.route)
        for _ in 0 ..< 300 {
            try await ProviderRetryPolicy.wait(100, cancellation: cancellation)
            if network.isSatisfied() { return }
        }
        throw RouteTimeout()
    }

    private struct RouteTimeout: Error {}

    private func attempt(_ member: WorkflowModel, context: Context, original: StreamOptions, out: AssistantMessageStream.Continuation) async throws -> AssistantMessage {
        let cancellation = original.cancellation
        try cancellation?.throwIfCancelled()
        try await waitForRoute(cancellation)
        let resolved: ResolvedProvider
        if let cached = lock.withLock({ choice }), cached.0 == member {
            resolved = cached.1
        } else {
            lock.withLock { choice = nil }
            resolved = try await resolve(member)
            lock.withLock { choice = (member, resolved) }
            selected(member, resolved.model)
        }
        var model = resolved.model
        var options = original
        let auth = try await resolved.authResolver?(model, original.sessionId)
        if let base = auth?.baseURL, !base.isEmpty { model.baseURL = base }
        options.resolvedAuth = auth
        options.apiKey = auth?.token
        options.metadata = auth?.metadata
        options.headers = nil
        if !model.reasoning { options.reasoning = nil; options.thinkingBudgets = nil }
        let token = UUID()
        lock.withLock { active = token }
        defer { lock.withLock { active = nil } }
        if let bridge = original.cursorExecBridge {
            options.cursorExecBridge = CursorExecBridge(cwd: bridge.cwd) { [self] call in
                let accepted = lock.withLock {
                    guard active == token else { return false }
                    committed = true
                    return true
                }
                guard accepted else {
                    return ToolResultMessage(toolCallId: call.id, toolName: call.name, content: [.text(TextContent(text: "本次尝试已结束"))], isError: true)
                }
                return await bridge.execute(call)
            }
        }
        try cancellation?.throwIfCancelled()
        let response = try await send(model, context, options)
        var start: AssistantMessageEvent?
        for await event in response {
            switch event {
            case .start: start = event
            case .done, .error: break
            default:
                lock.withLock { committed = true }
                if let buffered = start { out.push(buffered); start = nil }
                out.push(event)
            }
        }
        let final = await response.result()
        if !final.content.isEmpty || final.stopReason != .error {
            lock.withLock { committed = true }
            if let start { out.push(start) }
        }
        return final
    }

    private func relay(_ context: Context, options: StreamOptions, out: AssistantMessageStream.Continuation) async {
        let pinned = lock.withLock { choice?.0 }
        let members = pinned.map { [$0] } ?? schedule.order(group)
        let cancellation = options.cancellation
        var last: AssistantMessage?
        outer: for member in members {
            var retries = 0
            while true {
                var final: AssistantMessage
                var timedOutWaiting = false
                do {
                    final = try await attempt(member, context: context, original: options, out: out)
                } catch {
                    timedOutWaiting = error is RouteTimeout
                    let failure = timedOutWaiting ? ProviderFailure(message: "网络未连接", transportDomain: NSURLErrorDomain, transportCode: NSURLErrorNotConnectedToInternet) : Self.failure(error)
                    let stopped = error is CancellationError || cancellation?.isCancelled == true || failure.category == .cancelled
                    final = AssistantMessage(content: [], api: used?.model.api ?? "group-local", provider: member.provider.rawValue, model: member.model, stopReason: stopped ? .aborted : .error, errorMessage: failure.message)
                    final.failure = failure
                }
                last = final
                guard final.stopReason == .error, let failure = final.providerFailure, cancellation?.isCancelled != true else { break outer }
                let decision = GroupDecision.decide(failure, always: group.fallbackPolicy == .always, retries: retries, committed: lock.withLock { committed })
                guard decision != .stop else { break outer }
                if decision == .offline || !network.isSatisfied() {
                    guard retries < 2, !timedOutWaiting else { break outer }
                    do {
                        if network.isSatisfied() {
                            await notify(.route)
                            try await ProviderRetryPolicy.wait(1000, cancellation: cancellation)
                        } else {
                            try await waitForRoute(cancellation)
                        }
                    } catch { break outer }
                    retries += 1
                    continue
                }
                switch decision {
                case .stop, .offline: break outer
                case .advance(let seconds):
                    let hint = (failure.retryAfterMs ?? failure.rateLimitResetMs ?? 0) / 1000
                    let delay = hint.isFinite && hint > 0 ? min(86400, hint) : seconds
                    schedule.cool(member, in: group, seconds: delay)
                    continue outer
                case .retry:
                    retries += 1
                    await notify(.handshake)
                    do { try await ProviderRetryPolicy.wait(UInt64(retries * 500), cancellation: cancellation) } catch { break outer }
                }
            }
        }
        var final = last ?? AssistantMessage(content: [], api: "group-local", provider: "group", model: "", stopReason: .error, errorMessage: "模型组为空")
        if cancellation?.isCancelled == true { final.stopReason = .aborted }
        // Do not let AgentLoop retry the whole group or rewind a partially streamed reply.
        if final.stopReason == .error {
            var failure = final.providerFailure ?? ProviderFailure(message: final.errorMessage ?? "服务商错误")
            failure.shouldRetry = false
            final.failure = failure
            out.push(.error(reason: .error, error: final))
        } else if final.stopReason == .aborted {
            out.push(.error(reason: .aborted, error: final))
        } else {
            out.push(.done(reason: final.stopReason, message: final))
        }
        out.end(final)
    }

    private static func failure(_ error: any Error) -> ProviderFailure {
        if let resolution = error as? ProviderResolutionError {
            switch resolution {
            case .missingCredentials: return ProviderFailure(message: error.localizedDescription, httpStatus: 401)
            case let .unresolved(message, reason):
                switch reason {
                case .quota: return ProviderFailure(message: message, httpStatus: 402)
                case .authentication: return ProviderFailure(message: message, httpStatus: 401)
                case .rateLimit: return ProviderFailure(message: message, httpStatus: 429)
                case .server: return ProviderFailure(message: message, httpStatus: 503)
                case .network, .timeout: return ProviderFailure(message: message, transportDomain: NSURLErrorDomain, transportCode: NSURLErrorTimedOut)
                case .offline: return ProviderFailure(message: message, transportDomain: NSURLErrorDomain, transportCode: NSURLErrorNotConnectedToInternet)
                default: break
                }
            }
        }
        return ProviderFailure.capture(error)
    }
}
