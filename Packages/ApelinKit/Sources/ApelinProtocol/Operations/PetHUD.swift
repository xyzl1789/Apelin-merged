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
    public var showInApp: Bool?
    public var applicationInForeground: Bool?
    public init(enabled: Bool, interactive: Bool, lifecycle: Int, applicationPID: Int32,
                manualActivation: Bool? = nil, intentSequence: UInt64, expectedEpoch: String,
                showInApp: Bool? = nil, applicationInForeground: Bool? = nil) {
        self.enabled = enabled
        self.interactive = interactive
        self.lifecycle = lifecycle
        self.applicationPID = applicationPID
        self.manualActivation = manualActivation
        self.intentSequence = intentSequence
        self.expectedEpoch = expectedEpoch
        self.showInApp = showInApp
        self.applicationInForeground = applicationInForeground
    }
}
public struct PetHUDStatusRequest: OperationRequest {
    public typealias Response = PetHUDStatus
    public static let operation = AppOperation.petHUDStatus
    public init() {}
}
/// 只读呈现来自后台实际生命周期与认证窗口，不是用户期望或控制命令。
public enum PetHUDPresentation: String, Codable, Sendable {
    case stopped, starting, stopping, runningInteractive, runningPassThrough
}

public struct PetHUDStatus: Codable, Sendable, Equatable {
    public var epoch: String
    public var summary: String
    public var manualActivation: Bool
    public var windowReady: Bool
    /// 旧后台或尚未核验的状态为 nil；调用方不得将未知解释成关闭或运行。
    public var presentation: PetHUDPresentation?
    public init(epoch: String, summary: String = "桌宠已关闭", manualActivation: Bool = false,
                windowReady: Bool = false, presentation: PetHUDPresentation? = nil) {
        self.epoch = epoch
        self.summary = summary
        self.manualActivation = manualActivation
        self.windowReady = windowReady
        self.presentation = presentation
    }
    private enum CodingKeys: String, CodingKey {
        case epoch, summary, manualActivation, windowReady, presentation
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        epoch = try values.decode(String.self, forKey: .epoch)
        summary = try values.decode(String.self, forKey: .summary)
        manualActivation = try values.decode(Bool.self, forKey: .manualActivation)
        windowReady = try values.decode(Bool.self, forKey: .windowReady)
        // 未知阶段不能使客户端误报运行，保留后台诊断作为兼容回退。
        presentation = try values.decodeIfPresent(String.self, forKey: .presentation)
            .flatMap { PetHUDPresentation(rawValue: $0) }
    }
}
extension ApelinService {
    public func petHUDConfigure(_ request: PetHUDConfigureRequest) async throws -> PetHUDStatus { try await send(request) }
    public func petHUDStatus() async throws -> PetHUDStatus { try await send(PetHUDStatusRequest()) }
}
