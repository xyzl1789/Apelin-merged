import Foundation

/// 每日签到属于哪些平台。每个平台的登录凭据与「模型服务商」里的是同一份，
/// 因此这里只认登录过的账号，不另存 token。
public enum CheckInPlatform: String, Codable, Sendable, CaseIterable {
    case workBuddy = "workbuddy"
    case workBuddyAI = "workbuddy-ai"
    case traeCN = "trae-cn"
    case qoderCN = "qoder-cn"
    case qoder = "qoder"
    case raccoon

    /// 小浣熊按北京时间零点换日，其他平台沿用设备的本地日历。
    public var checkInCalendar: Calendar {
        guard self == .raccoon else { return .current }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        return calendar
    }

    /// 平台首账号的默认存储名；Trae CN 的平台名与凭据存储名不同。
    public var accountID: String { self == .traeCN ? "trae" : rawValue }

    public var provider: AgentProvider {
        switch self {
        case .workBuddy: .workBuddy
        case .workBuddyAI: .workBuddyAI
        case .traeCN: .trae
        case .qoderCN: .qoderCN
        case .qoder: .qoder
        case .raccoon: .raccoon
        }
    }

    /// 平台自己的名字，品牌名不翻译。
    public var brand: String {
        switch self {
        case .workBuddy: "WorkBuddy"
        case .workBuddyAI: "WorkBuddy AI"
        case .traeCN: "Trae CN"
        case .qoderCN: "Qoder CN"
        case .qoder: "Qoder"
        case .raccoon: "Raccoon"
        }
    }
}

/// 成长中心里一项动作的结果。只带标题、成败和一句已经翻好的原因，
/// 服务端正文与 token 都不进这里，穿过协议线也就到不了界面。
public struct CheckInDetail: Codable, Sendable, Equatable {
    public var title: String
    public var succeeded: Bool
    /// 一句中文说明（成功写拿到什么，失败写为什么没做成），最多 120 字符。
    public var note: String

    public init(title: String, succeeded: Bool, note: String) {
        self.title = String(title.prefix(80))
        self.succeeded = succeeded
        self.note = String(note.prefix(120))
    }
}

/// 一个平台今天的结果。`claimed` 与 `alreadyClaimed` 是「今天签到了」，
/// 服务端不会给第二次；`nothingToDo` 是没有活动可领，明天再问。
public enum CheckInOutcome: String, Codable, Sendable {
    case claimed
    case alreadyClaimed
    /// 官网仍待用户验证和领取，不计入已完成。
    case claimable
    case nothingToDo
    case notSignedIn
    case failed
}

/// 失败时机器可读的原因，页面自己翻成本地话。服务端正文（可能含 token 或
/// 账号信息）永远不回给 App。
public enum CheckInReason: String, Codable, Sendable {
    /// 凭据缺失或已失效，需要重新登录这个账号。
    case signedOut
    case network
    /// 服务端限流，今天稍晚再试。
    case rateLimited
    /// 服务端拒绝了这个请求（设备标识被拒、领取被拒）。
    case rejected
    /// 服务端错误码或无法识别的响应。
    case server
}

/// 同一平台的实际账号；未带账号的旧记录只归平台首账号。
public struct CheckInTarget: Codable, Sendable, Hashable {
    public var platform: CheckInPlatform
    public var accountID: String

    public init(platform: CheckInPlatform, accountID: String? = nil) {
        self.platform = platform
        self.accountID = accountID ?? platform.accountID
    }
}

/// 一个平台一次签到的结果，可直接缓存与展示：不含 token，也不含响应正文。
public struct CheckInResult: Codable, Sendable, Equatable {
    public var platform: CheckInPlatform
    /// 真实凭据存储 ID。旧记录缺失时仅按平台首账号解释，绝不分配给附加账号。
    public var accountID: String?
    public var target: CheckInTarget { CheckInTarget(platform: platform, accountID: accountID) }
    public var outcome: CheckInOutcome
    /// 本次或今日领到的积分，服务端给的写法，最多 32 字符。
    public var credit: String?
    /// 账户当前可用积分/额度；查不到时保持 nil，绝不写成 0。
    public var available: String?
    /// 账户累计已用积分/额度；查不到时保持 nil。
    public var used: String?
    /// 活动累计积分等平台额外统计，不能当作当前余额。
    public var total: String?
    /// 连续签到天数。
    public var streak: Int?
    /// 失败或「没有活动」时的原因，页面据此本地化。
    public var reason: CheckInReason?
    /// 机器可读原因对应的可读细节：HTTP/业务码、设备号或活动状态；不包含 token。
    public var message: String?
    /// 成长中心里各动作的结果：没做完的写清原因，红点据此亮起。
    public var details: [CheckInDetail]?
    /// 这次结果是谁给的、什么时候，按对应平台的日历日判断是否还新鲜。
    public var updatedAt: Date

    public init(platform: CheckInPlatform, outcome: CheckInOutcome, credit: String? = nil,
                available: String? = nil, used: String? = nil, total: String? = nil,
                streak: Int? = nil, reason: CheckInReason? = nil, message: String? = nil,
                details: [CheckInDetail]? = nil, updatedAt: Date = Date(), accountID: String? = nil) {
        self.platform = platform
        self.accountID = accountID
        self.outcome = outcome
        self.credit = credit
        self.available = available
        self.used = used
        self.total = total
        self.streak = streak
        self.reason = reason
        self.message = message
        self.details = details
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case platform, accountID, outcome, credit, available, used, total, streak, reason, message, details, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        platform = try values.decode(CheckInPlatform.self, forKey: .platform)
        accountID = try values.decodeIfPresent(String.self, forKey: .accountID)
        outcome = try values.decode(CheckInOutcome.self, forKey: .outcome)
        credit = try values.decodeIfPresent(String.self, forKey: .credit)
        available = try values.decodeIfPresent(String.self, forKey: .available)
        used = try values.decodeIfPresent(String.self, forKey: .used)
        total = try values.decodeIfPresent(String.self, forKey: .total)
        streak = try values.decodeIfPresent(Int.self, forKey: .streak)
        reason = try values.decodeIfPresent(CheckInReason.self, forKey: .reason)
        message = try values.decodeIfPresent(String.self, forKey: .message)
        details = try values.decodeIfPresent([CheckInDetail].self, forKey: .details)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(platform, forKey: .platform)
        try values.encodeIfPresent(accountID, forKey: .accountID)
        try values.encode(outcome, forKey: .outcome)
        try values.encodeIfPresent(credit, forKey: .credit)
        try values.encodeIfPresent(available, forKey: .available)
        try values.encodeIfPresent(used, forKey: .used)
        try values.encodeIfPresent(total, forKey: .total)
        try values.encodeIfPresent(streak, forKey: .streak)
        try values.encodeIfPresent(reason, forKey: .reason)
        try values.encodeIfPresent(message, forKey: .message)
        try values.encodeIfPresent(details, forKey: .details)
        try values.encode(updatedAt, forKey: .updatedAt)
    }

    /// 凭据对应的账号是否已经领过当天奖励。
    public var isDone: Bool {
        outcome == .claimed || outcome == .alreadyClaimed
    }

    /// 小浣熊只核对领取状态，目前没有独立的额度查询适配器。
    public var shouldRefreshQuota: Bool { isDone && platform != .raccoon }

    public func isCurrentDay(at now: Date = Date()) -> Bool {
        platform.checkInCalendar.isDate(updatedAt, inSameDayAs: now)
    }
}

/// 签到请求：`platforms` 为空表示所有平台；`accountIDs` 缺失表示这些平台的全部账号。
/// 明确传空账号数组则不操作任何账号；`force` 为 false 时复用各账号当天缓存。
public struct AgentCheckInRequest: OperationRequest {
    public typealias Response = AgentCheckInResponse
    public static let operation = AppOperation.agentCheckIn
    public var platforms: [CheckInPlatform]
    public var force: Bool
    public var accountIDs: [String]?
    public init(platforms: [CheckInPlatform] = [], force: Bool = false, accountIDs: [String]? = nil) {
        self.platforms = platforms
        self.force = force
        self.accountIDs = accountIDs
    }
}

/// 每个被问到的实际账号一行；整个平台未登录时保留首账号占位，便于前往登录。
public struct AgentCheckInResponse: Codable, Sendable, Equatable {
    public var results: [CheckInResult]
    public init(results: [CheckInResult] = []) {
        self.results = results
    }
}

public extension ApelinService {
    func agentCheckIn(platforms: [CheckInPlatform] = [], force: Bool = false, accountIDs: [String]? = nil) async throws -> AgentCheckInResponse {
        try await send(AgentCheckInRequest(platforms: platforms, force: force, accountIDs: accountIDs))
    }
}
