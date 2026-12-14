/// Owns one distribution attempt. A target is advanced only after its build
/// succeeded, so a failed page's Retry never reruns an earlier artifact.
final class BuildWorkflowTargets {
    static let order = ["roothide", "rootless"]

    private let targets: [String]
    private var completed: Set<String> = []

    init<S: Sequence>(_ selected: S) where S.Element == String {
        let requested = Set(selected)
        targets = Self.order.filter(requested.contains)
    }

    /// 一轮构建固定待处理列表。失败项留到重试，成功项不再入队。
    var pending: [String] { targets.filter { !completed.contains($0) } }

    var next: String? { pending.first }

    @discardableResult
    func markSucceeded(_ target: String) -> String? {
        guard targets.contains(target) else { return nil }
        completed.insert(target)
        return next
    }
}
