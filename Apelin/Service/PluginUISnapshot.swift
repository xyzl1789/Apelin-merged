import ApelinProtocol
import Foundation

/// 主应用只画原生验证过的插件自述；不包含视图树、会话、路径或权限对象。
struct PluginUIItem: Decodable, Equatable, Sendable {
    let surface: String
    let id: String
    let title: String
    let kind: String?
    let text: String?
    let detail: String?
    let subtitle: String?
    let progress: Double?
    let color: String?
    let symbol: String?
    let order: Int?
    let screen: String?
    let position: String?
    let slot: String?
    let toggleValue: Bool?
    let actionTitle: String?
    let anchor: String?
    let offsetX: Double?
    let offsetY: Double?
    let width: Double?
    let height: Double?
    let draggable: Bool?
    let hasTap: Bool
    let hasToggle: Bool
}

/// 身份由本次监督票据给出，JSON 内的插件自述不能创建或更换它。
struct PluginUIInstance: Equatable, Sendable {
    let binding: AgentPluginBinding
    let revision: UInt64
    let slots: [PluginUIItem]

    init(binding: AgentPluginBinding, snapshotJSON: String) throws {
        guard APPluginValidateUISnapshot(snapshotJSON, binding.pluginID, binding.reviewDigest) else {
            throw Self.invalid
        }
        let decoded = try JSONDecoder().decode(Payload.self, from: Data(snapshotJSON.utf8))
        guard decoded.pluginID == binding.pluginID, decoded.reviewDigest == binding.reviewDigest else {
            throw Self.invalid
        }
        self.binding = binding
        revision = decoded.revision
        slots = decoded.slots
    }

    private struct Payload: Decodable {
        let pluginID: String
        let reviewDigest: String
        let revision: UInt64
        let slots: [PluginUIItem]
    }

    static var invalid: NSError {
        NSError(domain: "com.xyzl.apelin.plugin-ui", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "插件界面数据已失效、超出范围或不属于本次实例。"])
    }
}

struct PluginUIActionResult: Sendable {
    let instance: PluginUIInstance
    /// 原生核心已封闭为 title／message／openPanel；不接发送提示、命令或审批指令。
    let responseJSON: String
}

/// 命令仍绑定本次隔离实例、原生修订和已验证的自有插槽；名称不是权限。
struct PluginCommandItem: Equatable, Sendable {
    let binding: AgentPluginBinding
    let revision: UInt64
    let item: PluginUIItem
}
