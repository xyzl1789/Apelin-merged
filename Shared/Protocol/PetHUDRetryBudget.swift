import Foundation

/// 单调时钟下每分钟最多三次，至少间隔五秒；失败、崩溃或默认开关均不会清空预算。
/// 不创建计时器或进程，由唯一监督器在下一次串行检查时申请一次。
struct PetHUDRetryBudget: Sendable {
    private var attempts: [TimeInterval] = []
    private var lastSeen: TimeInterval?

    mutating func take(at now: TimeInterval) -> Bool {
        guard now.isFinite, now >= 0, lastSeen.map({ now >= $0 }) ?? true else { return false }
        lastSeen = now
        attempts.removeAll { now - $0 >= 60 }
        guard attempts.count < 3, attempts.last.map({ now - $0 >= 5 }) ?? true else { return false }
        attempts.append(now)
        return true
    }
}
