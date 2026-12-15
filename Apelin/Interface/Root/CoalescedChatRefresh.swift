import Foundation

/// 事件立即进入运行时；只合并随后要绘制的页面更新。
/// 第一个事件确定本批期限，持续输出不能把刷新无限向后推迟。
@MainActor
final class CoalescedChatRefresh<ID: Hashable & Sendable> {
    struct Change {
        var summaryChanged: Bool
        var filesMayHaveChanged: Bool
    }

    private let interval: Duration
    private let apply: @MainActor ([ID: Change]) -> Void
    private var pending: [ID: Change] = [:]
    private var scheduled: Task<Void, Never>?

    init(interval: Duration = .milliseconds(100), apply: @escaping @MainActor ([ID: Change]) -> Void) {
        self.interval = interval
        self.apply = apply
    }

    func enqueue(_ id: ID, summaryChanged: Bool, filesMayHaveChanged: Bool) {
        let previous = pending[id]
        pending[id] = Change(
            summaryChanged: summaryChanged || previous?.summaryChanged == true,
            filesMayHaveChanged: filesMayHaveChanged || previous?.filesMayHaveChanged == true
        )
        guard scheduled == nil else { return }
        let delay = interval
        scheduled = Task { [weak self] in
            do { try await Task.sleep(for: delay) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            scheduled = nil
            let changes = pending
            pending.removeAll(keepingCapacity: true)
            // 先取走本批，回调期间到达的新变化属于下一批。
            if !changes.isEmpty { apply(changes) }
        }
    }

    /// 结构变化已经完整刷新页面时，丢弃被那次刷新覆盖的绘制请求。
    func cancel() {
        scheduled?.cancel()
        scheduled = nil
        pending.removeAll(keepingCapacity: true)
    }
}
