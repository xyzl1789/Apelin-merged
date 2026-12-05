import Foundation

extension ChatRuntime {
    /// 只读内存记录，不调用 transcript()，不加载历史或附件、不取代既有 UI/通知观察者。
    func petHUDMirror(epoch: String, sequence: UInt64) -> PetHUDMirrorDocument {
        let now = ProcessInfo.processInfo.systemUptime
        let connected = isLoaded && isReconciled && petHUDHostCheckedAt.map { now >= $0 && now - $0 < 8 } == true
        let titles = Dictionary(summaries.map { ($0.id, $0.displayTitle) }, uniquingKeysWith: { first, _ in first })
        let projected = petHUDMirrorProjection.project(records: Array(records.values), titles: titles, connected: connected)
        return PetHUDMirrorDocument(epoch: epoch, sequence: sequence, observedAt: now, connected: connected,
                                    activeWorkCount: projected.count, sessions: projected.sessions)
    }
}
