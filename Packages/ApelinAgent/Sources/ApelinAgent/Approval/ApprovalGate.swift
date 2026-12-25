import struct ApelinProtocol.AgentQuestionAnswer
import enum ApelinProtocol.AgentRunModeRules
import enum ApelinProtocol.AgentQuestionRules
import Foundation
import KWWKAI

public enum ApprovalError: Error, Equatable, LocalizedError {
    case unknownRequest
    /// An answer that is not one to the request's question, or an answer
    /// to a request that asked none.
    case answerDoesNotFit
    public var errorDescription: String? {
        switch self {
        case .unknownRequest: "这一审批请求已不在等待决定：它可能已被自动处理，或所在会话已重启。"
        case .answerDoesNotFit: "这个回答不符合问题的要求。"
        }
    }
}

/// Holds the calls waiting for a decision. A waiting call resumes only on
/// `resolve` or cancellation (abort): an app that is not connected leaves it
/// waiting, and nothing approves by default.
actor ApprovalGate {
    private struct PendingApproval {
        let request: ApprovalRequest
        let continuation: CheckedContinuation<ApprovalDecision, Never>
        var decision: ApprovalDecision?
        var eventPublished = false
        let generation: UInt64
        let token: UUID
    }

    private var waiting: [String: PendingApproval] = [:]
    /// The answers given to questions, from `resolve` until `ask` takes them.
    private var answers: [String: AgentQuestionAnswer] = [:]
    /// What the reader added to an approval, from `resolve` until the call
    /// that asked takes it (`takeNote`): a word about the run that is
    /// starting, which only the model reads.
    private var notes: [String: String] = [:]
    private var sessionFingerprints: Set<String> = []
    private let emit: @Sendable (AgentSessionEvent) async -> Void

    init(emit: @escaping @Sendable (AgentSessionEvent) async -> Void) {
        self.emit = emit
    }

    var pending: [ApprovalRequest] {
        waiting.values.compactMap { $0.decision == nil ? $0.request : nil }.sorted { $0.id < $1.id }
    }

    func isRemembered(_ fingerprint: String) -> Bool {
        sessionFingerprints.contains(fingerprint)
    }

    /// Emits `approvalRequested` and suspends until a decision arrives.
    func request(
        _ request: ApprovalRequest,
        cancellation: CancellationHandle?,
        generation: UInt64 = 0,
    ) async -> ApprovalDecision {
        let id = request.id
        guard waiting[id] == nil else { return .deny(reason: "重复的审批请求") }
        let token = UUID()
        let registration = cancellation?.onCancel { reason in
            Task { await self.cancel(id, reason: reason ?? "aborted", token: token) }
        }
        defer { registration?.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard cancellation?.isCancelled != true, !Task.isCancelled, waiting[id] == nil else {
                    // 未发布的请求没有对应的结束事件，不能抵消别的审批。
                    continuation.resume(returning: .deny(reason: "aborted"))
                    return
                }
                waiting[id] = PendingApproval(
                    request: request, continuation: continuation, generation: generation, token: token,
                )
                Task { await self.publishRequest(request) }
            }
        } onCancel: {
            Task { await self.cancel(id, reason: "aborted", token: token) }
        }
    }

    private func publishRequest(_ request: ApprovalRequest) async {
        await emit(.approvalRequested(request))
        guard var entry = waiting[request.id] else { return }
        entry.eventPublished = true
        waiting[request.id] = entry
        await finishIfReady(request.id)
    }

    func resolve(
        _ id: String,
        decision: ApprovalDecision,
        answer: AgentQuestionAnswer? = nil,
        note: String? = nil,
    ) async throws {
        guard var entry = waiting[id], entry.decision == nil else { throw ApprovalError.unknownRequest }
        // A question is answered with approve and an answer that fits it,
        // or skipped with deny; nothing else carries an answer. Refused
        // before anything is taken, so the question goes on waiting.
        if case let .question(question) = entry.request.detail {
            if case .approve = decision {
                guard let answer, AgentQuestionRules.accepts(answer, for: question) else {
                    throw ApprovalError.answerDoesNotFit
                }
                answers[id] = answer
            }
        } else if answer != nil {
            throw ApprovalError.answerDoesNotFit
        }
        entry.decision = decision
        waiting[id] = entry
        // A denial carries its reason in the decision; a note belongs to an
        // approval, and an empty one is no note at all.
        if case .approve = decision,
           let note = note?.trimmingCharacters(in: .whitespacesAndNewlines),
           !note.isEmpty
        {
            notes[id] = String(note.prefix(AgentRunModeRules.maximumNoteLength))
        }
        if case .approve(.session) = decision, entry.request.allowsSessionScope {
            sessionFingerprints.insert(entry.request.fingerprint)
        }
        await finishIfReady(id)
    }

    private func finishIfReady(_ id: String) async {
        guard let entry = waiting[id], entry.eventPublished, let decision = entry.decision else { return }
        waiting[id] = nil
        await emit(.approvalResolved(requestID: id, decision: decision))
        entry.continuation.resume(returning: decision)
    }

    /// Asks a question (`detail.question`) and waits: the reader's answer,
    /// or nil when they skipped it or the run was stopped.
    func ask(
        _ request: ApprovalRequest,
        cancellation: CancellationHandle?,
        generation: UInt64 = 0,
    ) async -> AgentQuestionAnswer? {
        let decision = await self.request(request, cancellation: cancellation, generation: generation)
        let answer = answers.removeValue(forKey: request.id)
        guard case .approve = decision else { return nil }
        return answer
    }

    /// What the reader added to this request's approval, once.
    func takeNote(_ id: String) -> String? {
        notes.removeValue(forKey: id)
    }

    func cancel(_ id: String, reason: String, token: UUID? = nil) async {
        if let token, waiting[id]?.token != token { return }
        guard var entry = waiting[id], entry.decision == nil else { return }
        entry.decision = .deny(reason: reason)
        waiting[id] = entry
        await finishIfReady(id)
    }

    func cancelAll(reason: String, generation: UInt64? = nil) async {
        let registrations = waiting.compactMap { id, entry -> (String, UUID)? in
            generation == nil || entry.generation == generation ? (id, entry.token) : nil
        }.sorted { $0.0 < $1.0 }
        for (id, token) in registrations {
            await cancel(id, reason: reason, token: token)
        }
    }
}
