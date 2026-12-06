import Foundation

/// 只有设置页的真实主应用可提交；没有命令、路径、源状态或审批字段。
public struct PetHUDConfigureRequest: OperationRequest {
    public typealias Response = PetHUDStatus
    public static let operation = AppOperation.petHUDConfigure
    public var enabled: Bool
    public var interactive: Bool
    public var lifecycle: Int
    /// 只作为本机查询定位，后台必须重读完整内核身份和严格 application 角色。
    public var applicationPID: Int32
    /// nil 不改变本轮点击；此字段从不持久化，换主应用实例或宿主重启即清除。
    public var manualActivation: Bool?
    public var intentSequence: UInt64
    /// 手动点击和设置都绑定读到的这一轮宿主；旧宿主请求不能在重启后重放。
    public var expectedEpoch: String
    public init(enabled: Bool, interactive: Bool, lifecycle: Int, applicationPID: Int32,
                manualActivation: Bool? = nil, intentSequence: UInt64, expectedEpoch: String) {
        self.enabled = enabled
        self.interactive = interactive
        self.lifecycle = lifecycle
        self.applicationPID = applicationPID
        self.manualActivation = manualActivation
        self.intentSequence = intentSequence
        self.expectedEpoch = expectedEpoch
    }
}
public struct PetHUDStatusRequest: OperationRequest {
    public typealias Response = PetHUDStatus
    public static let operation = AppOperation.petHUDStatus
    public init() {}
}
public struct PetHUDStatus: Codable, Sendable, Equatable {
    public var epoch: String
    public var summary: String
    public var manualActivation: Bool
    public var windowReady: Bool
    public init(epoch: String, summary: String = "桌宠已关闭", manualActivation: Bool = false, windowReady: Bool = false) {
        self.epoch = epoch
        self.summary = summary
        self.manualActivation = manualActivation
        self.windowReady = windowReady
    }
}
extension ApelinService {
    public func petHUDConfigure(_ request: PetHUDConfigureRequest) async throws -> PetHUDStatus { try await send(request) }
    public func petHUDStatus() async throws -> PetHUDStatus { try await send(PetHUDStatusRequest()) }
}
