import Foundation

/// 只在监督 actor 内使用。维护租约先于异步停止建立，避免停止后到落盘前被其他页面重新启动。
/// 票据不授予文件写入或执行权，只阻止同 ID 的新启动、派发和另一笔维护；旧回调不能清掉新租约。
struct PluginMaintenanceLedger: Sendable {
    private var leases: [String: UUID] = [:]

    func contains(_ identifier: String) -> Bool { leases[identifier] != nil }

    mutating func begin(_ identifier: String) -> UUID? {
        guard !identifier.isEmpty, leases[identifier] == nil, leases.count < 64 else { return nil }
        let ticket = UUID()
        leases[identifier] = ticket
        return ticket
    }

    @discardableResult
    mutating func finish(_ identifier: String, ticket: UUID) -> Bool {
        guard leases[identifier] == ticket else { return false }
        leases.removeValue(forKey: identifier)
        return true
    }
}
