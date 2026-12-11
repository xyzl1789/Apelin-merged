import ApelinCore
import ApelinProtocol
import Foundation

/// 只保存任务引用；任务由宿主持有，离开页面不取消下载，也不保存密码或归档绝对路径。
struct AndroidEnvironmentTask: Codable, Equatable {
    enum Work: String, Codable { case setup, removal, selfTest }
    var taskID: String
    var work: Work
    var title: String
    var doneTitle: String

    var handle: TaskHandle { TaskHandle(taskID: TaskID(taskID), kind: .environment) }
    var progressWork: EnvironmentTaskProgress.Work {
        switch work {
        case .setup: return .androidSetup
        case .removal: return .androidRemoval
        case .selfTest: return .androidSelfTest
        }
    }
}

/// 逐项保留未知任务；整个列表损坏时拒绝覆写，避免一次加载失败抹掉可恢复任务。
@MainActor
final class AndroidEnvironmentTasks {
    private static let key = "androidEnvironmentActiveTasks.v1"
    private var records = PreservedList<AndroidEnvironmentTask>()
    private var canWrite = true
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        guard let data = defaults.data(forKey: Self.key) else { return }
        do { records = try JSONDecoder().decode(PreservedList<AndroidEnvironmentTask>.self, from: data) }
        catch { canWrite = false }
    }

    var items: [AndroidEnvironmentTask] { records.items }

    func remember(_ task: AndroidEnvironmentTask) throws {
        guard canWrite else { throw Failure.unreadable }
        records.items.removeAll { $0.taskID == task.taskID }
        records.items.insert(task, at: 0)
        try save()
    }

    func forget(_ id: String) throws {
        guard canWrite else { throw Failure.unreadable }
        records.items.removeAll { $0.taskID == id }
        try save()
    }

    private func save() throws {
        let data = try JSONEncoder().encode(records)
        defaults.set(data, forKey: Self.key)
    }

    private enum Failure: LocalizedError {
        case unreadable
        var errorDescription: String? { String(localized: "Unable to read saved Android tasks. The original data has been kept.") }
    }
}
