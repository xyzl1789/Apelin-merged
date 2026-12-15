import ApelinProtocol
import Foundation

/// Runs model connectivity probes outside the session actor so a stop request
/// cancels only the probe it names, never an open chat.
actor ModelTestRuns {
    private var tasks: [TaskID: Task<Void, Never>] = [:]
    /// A task stays known after it finishes so a late cancel is still treated
    /// as a model-test cancel, never as a request to abort an open chat.
    private var known: Set<TaskID> = []

    func start(id: TaskID, operation: @escaping @Sendable () async -> Void) {
        known.insert(id)
        let task = Task.detached(priority: .userInitiated) {
            await operation()
            await self.remove(id)
        }
        tasks[id] = task
    }

    func cancel(_ id: TaskID) -> Bool {
        guard known.contains(id) else { return false }
        if let task = tasks.removeValue(forKey: id) {
            task.cancel()
        }
        return true
    }

    private func remove(_ id: TaskID) {
        tasks.removeValue(forKey: id)
    }
}
