import Foundation

/// 仅供已认证桌宠通道的展示数据；不含正文、路径、参数、审批决策或设备所有者凭证。
struct PetHUDMirrorDocument: Encodable, Sendable {
    var version = 1
    var epoch: String
    var sequence: UInt64
    var observedAt: TimeInterval
    var connected: Bool
    var activeWorkCount: Int
    var sessions: [PetHUDMirrorSession]
}
struct PetHUDMirrorSession: Encodable, Equatable, Sendable {
    struct Approval: Encodable, Equatable, Sendable {
        var id: String
        var root: Bool
        var question: Bool
    }
    var sessionID: String
    var title: String
    var status: String
    var working: Bool
    var project: String?
    var approval: Approval?
}
