import ApelinProtocol
import Foundation

/// 手动压缩与页面的生命周期分离。每次尝试都有独立身份，重试不会复用旧回调。
@MainActor
final class ManualCompaction {
    struct Switch {
        let selection: ComposerModelSelection
        let name: String
        let window: Int
    }

    enum Status: Equatable {
        case running
        case cancelling
        case switching
        case finished(String)
        case failed(String)

        var failure: String? {
            if case let .failed(reason) = self { return reason }
            return nil
        }
    }

    let target: Switch?
    let previous: ComposerModelSelection?
    let previousDefault: ComposerModelSelection?
    var status: Status = .running
    var didNotify = false
    var task: Task<Void, Never>?
    var abort: Task<Void, Never>?
    var accepted: AgentOpenResponse?
    var eventStart = 0

    init(chat: UUID, target: Switch?) {
        self.target = target
        previous = ComposerModelSelection.selection(for: chat)
        previousDefault = ComposerModelSelection.current
    }
}

extension ChatRuntime {
    func startManualCompaction(_ id: UUID, target: ManualCompaction.Switch? = nil) {
        guard canStartManualCompaction(id), let session = records[id]?.sessionID else { return }
        let job = ManualCompaction(chat: id, target: target)
        noteManualCompactionAttempt(id)
        manualCompactions[id] = job
        job.task = Task { [weak self] in
            guard let self, self.manualCompactions[id] === job else { return }
            let status: ManualCompaction.Status?
            do {
                let result = try await self.compact(id, manual: job)
                job.accepted = nil
                switch result.outcome {
                case .cancelled:
                    status = nil
                case .failed:
                    status = .failed(result.message ?? String(localized: "Something went wrong. Try again."))
                case .tooShort:
                    status = .finished(target == nil ? "会话较短，无需压缩" : "会话较短，未压缩或切换模型")
                case .compacted:
                    if let target {
                        status = await self.applyAfterCompaction(target, job: job, id: id)
                    } else {
                        status = .finished("上下文已压缩")
                    }
                }
            } catch is CancellationError {
                status = nil
            } catch {
                ConversationJournal.compactFailed(error, session: session)
                status = .failed(error.readableMessage)
            }
            job.accepted = nil
            // 等停止请求落定再放行此会话排队的消息，避免迟到的停止打断下一轮。
            await job.abort?.value
            guard self.manualCompactions[id] === job else { return }
            job.task = nil
            if let status, job.status != .cancelling, self.records[id]?.sessionID == session {
                job.status = status
                if case .finished = status {
                    Task { [weak self, weak job] in
                        try? await Task.sleep(nanoseconds: 2_500_000_000)
                        guard let job, self?.manualCompactions[id] === job else { return }
                        self?.dismissManualCompaction(id)
                    }
                }
            } else {
                self.manualCompactions[id] = nil
            }
            self.onEventsChanged?(.init(id: id))
        }
        onEventsChanged?(.init(id: id))
    }

    func dismissManualCompaction(_ id: UUID) {
        guard manualCompactions[id]?.task == nil else { return }
        manualCompactions[id] = nil
        onEventsChanged?(.init(id: id))
    }

    func retryManualCompaction(_ id: UUID) {
        guard let job = manualCompactions[id], case .failed = job.status else { return }
        guard job.target == nil || ComposerModelSelection.selection(for: id) == job.previous else {
            dismissManualCompaction(id)
            return
        }
        startManualCompaction(id, target: job.target)
    }

    func cancelManualCompaction(_ id: UUID) {
        guard let job = manualCompactions[id], job.task != nil,
              job.status == .running || job.status == .cancelling else { return }
        job.status = .cancelling
        onEventsChanged?(.init(id: id))
        // 打开或提交尚未返回时只记意图，收到确认后再定向停止。
        guard let opened = job.accepted, job.abort == nil,
              records[id]?.task == opened.task, records[id]?.sessionID == opened.sessionID else { return }
        job.abort = Task { [weak self] in
            guard let self, self.manualCompactions[id] === job, job.accepted == opened,
                  self.records[id]?.task == opened.task, self.records[id]?.sessionID == opened.sessionID else { return }
            do {
                try await ApelinService.app.agentAbort(sessionID: opened.sessionID)
            } catch {
                guard self.manualCompactions[id] === job, job.accepted != nil else { return }
                ConversationJournal.compactFailed(error, session: opened.sessionID)
                job.abort = nil
                job.status = .running
                self.onEventsChanged?(.init(id: id))
            }
        }
    }

    private func applyAfterCompaction(
        _ target: ManualCompaction.Switch, job: ManualCompaction, id: UUID
    ) async -> ManualCompaction.Status? {
        // 只接受本次结束事件之后的用量，切换页面或重放时读到的旧值不能授权切换。
        var used: Int?
        for _ in 0 ..< 40 {
            guard manualCompactions[id] === job, job.status == .running, !Task.isCancelled,
                  let events = records[id]?.events else { return nil }
            let recent = events.dropFirst(job.eventStart)
            if let end = recent.lastIndex(where: { $0.kind == "compactionFinished" }),
               let figure = recent.suffix(from: end + 1).first(where: { $0.kind == "contextUsage" }),
               let usage = ChatContextUsage(figure.payload) {
                used = usage.tokens
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard manualCompactions[id] === job, job.status == .running, records[id] != nil,
              !Task.isCancelled, ComposerModelSelection.selection(for: id) == job.previous else { return nil }
        guard let used, used <= target.window else {
            return .failed("压缩后仍未确认用量符合 \(target.name) 的上限，已保留原模型。")
        }
        job.status = .switching
        onEventsChanged?(.init(id: id))
        ModelGroupStore.select(nil, for: id)
        ComposerModelSelection.choose(target.selection, for: id)
        if ComposerModelSelection.current == job.previousDefault {
            ComposerModelSelection.rememberSelection(target.selection)
        }
        _ = await configureModel(id, selection: target.selection)
        return .finished("已压缩并切换到 \(target.name)")
    }
}
