import Foundation

@main
struct CoalescedChatRefreshCheck {
    @MainActor
    static func main() async throws {
        typealias Scheduler = CoalescedChatRefresh<UUID>
        let first = UUID()
        let second = UUID()
        var shown = first
        var batches: [[UUID: Scheduler.Change]] = []
        var drawn: [UUID] = []
        let refresh = Scheduler(interval: .milliseconds(20)) { changes in
            batches.append(changes)
            if changes[shown] != nil { drawn.append(shown) }
        }
        for index in 0..<500 {
            refresh.enqueue(first, summaryChanged: index == 0, filesMayHaveChanged: index == 1)
        }
        refresh.enqueue(second, summaryChanged: false, filesMayHaveChanged: true)
        shown = second
        try await wait { batches.count == 1 }
        precondition(batches[0].count == 2, "同一窗口的多个会话合并成一批")
        precondition(batches[0][first]?.summaryChanged == true)
        precondition(batches[0][first]?.filesMayHaveChanged == true, "后续正文不能覆盖之前的文件变化")
        precondition(drawn == [second], "按绘制时的当前会话选择页面，不重绘已离开的会话")

        let beforeCancel = batches.count
        refresh.enqueue(first, summaryChanged: true, filesMayHaveChanged: false)
        refresh.cancel()
        refresh.enqueue(second, summaryChanged: false, filesMayHaveChanged: false)
        try await wait { batches.count > beforeCancel }
        precondition(batches.last?[first] == nil, "完整刷新后已取消批次不能再次覆盖页面")
        precondition(batches.last?[second] != nil, "取消旧批次不影响新事件")

        let beforeContinuous = batches.count
        for _ in 0..<20 {
            refresh.enqueue(second, summaryChanged: false, filesMayHaveChanged: false)
            try await Task.sleep(for: .milliseconds(5))
        }
        try await wait { batches.count > beforeContinuous }
        precondition(batches.count - beforeContinuous >= 2, "持续输出不能把刷新一直往后推迟")

        var deliveries = 0
        var reentrant: Scheduler!
        reentrant = Scheduler(interval: .milliseconds(10)) { _ in
            deliveries += 1
            if deliveries == 1 {
                reentrant.enqueue(second, summaryChanged: true, filesMayHaveChanged: false)
            }
        }
        reentrant.enqueue(first, summaryChanged: false, filesMayHaveChanged: true)
        try await wait { deliveries == 2 }
        reentrant.cancel()
        reentrant = nil
        print("通过：多会话事件合并、快速切换、取消隔离、持续输出期限和回调期间新事件")
    }

    @MainActor
    private static func wait(_ done: () -> Bool) async throws {
        for _ in 0..<500 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        preconditionFailure("刷新未在期限内触发")
    }
}
