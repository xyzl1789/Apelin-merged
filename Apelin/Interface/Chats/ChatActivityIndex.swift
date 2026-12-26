import UIKit

/// 只投影当前有效任务，不读历史页、不改变工作状态与项目排序。
struct ChatActivity: Equatable {
    let id: UUID
    let project: String?
    let phase: ChatTaskProgress.Phase
    let since: Date
    let request: UUID?

    static func ordered(_ entries: [Self]) -> [Self] {
        entries.sorted { a, b in
            if a.phase.needsInput != b.phase.needsInput { return a.phase.needsInput }
            if a.phase.needsInput, a.since != b.since { return a.since < b.since }
            return a.id.uuidString < b.id.uuidString
        }
    }

    /// 已按待操作优先有序。轮换只影响未被待操作占用的槽位。
    static func pair(_ ordered: [Self], step: Int) -> [Self] {
        guard ordered.count > 2, !ordered[1].phase.needsInput else { return Array(ordered.prefix(2)) }
        let pinned = ordered[0].phase.needsInput ? 1 : 0
        let count = ordered.count - pinned
        let start = step % count
        return (0 ..< 2).map { slot in slot < pinned ? ordered[slot] : ordered[pinned + (start + slot - pinned) % count] }
    }
}

@MainActor final class ChatActivityIndex {
    private(set) var items: [UUID: ChatActivity] = [:]
    private(set) var projects: [String?: [ChatActivity]] = [:]
    static let changed = Notification.Name("ChatActivityIndex.changed")

    func update(_ runtime: ChatRuntime, ids: Set<UUID>? = nil) {
        let candidates = ids ?? Set(runtime.records.keys).union(items.keys)
        var dirty = false
        let now = Date()
        for id in candidates {
            let next = project(runtime, id: id, now: now)
            if next != items[id] { items[id] = next; dirty = true }
        }
        guard dirty else { return }
        projects = Dictionary(grouping: items.values, by: \.project).mapValues { ChatActivity.ordered($0) }
        NotificationCenter.default.post(name: Self.changed, object: self)
    }

    private func project(_ runtime: ChatRuntime, id: UUID, now: Date) -> ChatActivity? {
        guard runtime.isReconciled, let record = runtime.records[id], record.replay == nil else { return nil }
        let local = runtime.composerTransitions[id]?.phase
        let manual = runtime.manualCompactions[id]?.status
        let signal = runtime.radarState(for: id)
        guard signal != nil || local != nil || manual == .running || manual == .switching || manual == .cancelling else { return nil }
        let phase: ChatTaskProgress.Phase
        var origin: Date?
        var requestID: UUID?
        if local == .stopping || manual == .cancelling { phase = .stopping }
        else if local == .submitting { phase = .submitting }
        else if signal == .approval || signal == .question {
            let request = runtime.pendingApproval(in: id)
            phase = signal == .question ? .question : (request?.runsAsRoot == true ? .rootApproval : .approval)
            requestID = request?.id ?? runtime.pendingWorkflowApproval(in: id)?.revision
            origin = request?.requestedAt
        } else if manual == .switching { phase = .switching }
        else if manual == .running { phase = .compacting }
        else if let local { phase = local }
        else if runtime.historyIsReady(id) {
            let transcript = runtime.transcript(id)
            let progress = transcript.taskProgress
            if transcript.isCompacting { phase = .compacting }
            else if record.isSending && !transcript.isWorking { phase = .sending }
            else if !progress.phase.terminal, progress.started != nil {
                phase = progress.phase
                origin = progress.phaseSince
            } else { phase = .working }
        } else { phase = record.isSending ? .sending : .working }
        guard !phase.terminal else { return nil }
        let prior = items[id]
        let continued = prior?.phase == phase && prior?.request == requestID
        return ChatActivity(id: id, project: record.summary.projectName, phase: phase,
                            since: origin ?? (continued ? prior?.since : nil) ?? now, request: requestID)
    }
}

/// 只为下一次情绪变化排一个唤醒；普通工具动画完全交给合成器。
final class ChatActivityIcon: UIView {
    private let image = UIImageView(frame: CGRect(x: 0, y: 0, width: 15, height: 20))
    private var value: ChatActivity?
    private var painted: ChatActivity?
    private var mood: TaskWaitingMood?
    private var change: Task<Void, Never>?
    @objc dynamic private var style = -1
    @objc dynamic private var moving = false

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 20, height: 20))
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        image.contentMode = .scaleAspectFit
        image.preferredSymbolConfiguration = .init(pointSize: 12, weight: .medium)
        image.center = CGPoint(x: 10, y: 10)
        addSubview(image)
        ChatBarMotion.watch(self, update: #selector(refresh), stop: #selector(pauseIcon))
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ next: ChatActivity?) {
        value = next
        isHidden = next == nil
        refresh()
    }
    override func didMoveToWindow() { super.didMoveToWindow(); refresh() }
    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previous) { painted = nil; refresh() }
    }
    @objc dynamic private func pauseIcon() {
        change?.cancel(); change = nil
        if let value { TaskGlyphMotion.still(TaskGlyphMotion.glyph(for: value.phase), on: image) }
        else { TaskGlyphMotion.stop(image); image.image = nil }
        painted = nil; mood = nil; moving = false
    }
    @objc dynamic private func refresh() {
        guard let value, window != nil, ChatBarMotion.visible else { pauseIcon(); return }
        var owner = superview
        while let view = owner {
            if view.isHidden { pauseIcon(); return }
            owner = view.superview
        }
        let now = Date()
        let animate = ChatMotion.allows(.tools)
        let next = animate ? TaskWaitingMood.resolve(value.phase, since: value.since, now: now) : nil
        guard painted != value || next != mood || style != ChatMotion.style || moving != animate else { return }
        change?.cancel(); change = nil
        image.tintColor = value.phase.presentation.color
        if let next {
            next.play(on: image)
            if let date = next.nextChange {
                let delay = min(180, max(0.05, date.timeIntervalSince(now) + 0.02))
                change = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    self.painted = nil
                    self.refresh()
                }
            }
        } else {
            TaskGlyphMotion.play(TaskGlyphMotion.glyph(for: value.phase), on: image,
                                 animated: animate, transition: moving && painted != nil, slot: 0)
        }
        painted = value; mood = next; style = ChatMotion.style; moving = animate
    }
}
