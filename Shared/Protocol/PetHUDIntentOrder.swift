import Foundation

/// 仅做设置请求的顺序归约；调用方须先以可信通道和内核快照认证来源。
/// await 前读取的旧来源若已被另一实例替换，不能再提交；同一来源的序号严格递增。
struct PetHUDIntentOrder: Sendable {
    private(set) var application: AppProcessIdentity?
    private(set) var sequence: UInt64 = 0

    mutating func accept(sequence: UInt64, source: AppProcessIdentity,
                         replacing expected: AppProcessIdentity?, previousHasExited: Bool) -> Bool {
        guard source.role == .application, sequence > 0 else { return false }
        if application == source {
            // 同一实例并发取证时，较新请求可能仍持有第一次提交前的 nil 快照。
            guard sequence > self.sequence else { return false }
        } else {
            guard application == expected, application == nil || previousHasExited else { return false }
        }
        application = source
        self.sequence = sequence
        return true
    }
}
