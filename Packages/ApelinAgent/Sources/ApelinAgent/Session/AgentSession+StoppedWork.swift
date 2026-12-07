import Foundation

extension AgentSession {
    /// 停止回执：watchdog 只观察本次捕获的工作，不会把后续运行算进来。
    public final class StoppedWork: @unchecked Sendable {
        private let lock = NSLock()
        private var ended = false
        let generation: UInt64

        init(_ tasks: [Task<Void, Never>], generation: UInt64 = 0) {
            self.generation = generation
            guard !tasks.isEmpty else {
                ended = true
                return
            }
            Task {
                for task in tasks {
                    await task.value
                }
                self.lock.withLock { self.ended = true }
            }
        }

        /// 只在快照中的运行与压缩任务都结束后变为 true。
        @objc public dynamic var hasEnded: Bool {
            lock.withLock { ended }
        }
    }
}
