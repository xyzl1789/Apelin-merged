import ApelinCore
import ApelinProtocol
import UIKit

/// 尚未改动的聊天接点只转发新版声明式UI接口；旧实例、授权、票据与执行接口不参与转发。
/// 新版目录仍由LurosPluginUISlotManager读取，旧监督器继续只向PluginUISlotManager推送内存实例。
@MainActor
extension PluginUISlotManager {
    var snapshot: PluginUISlotsSnapshot { LurosPluginUISlotManager.shared.snapshot }

    func applyMenuMutations(
        slot: String,
        to baseItems: [UIMenuElement],
        from presenter: UIViewController?,
        contextPayload: [String: JSONValue] = [:]
    ) -> [UIMenuElement] {
        LurosPluginUISlotManager.shared.applyMenuMutations(
            slot: slot, to: baseItems, from: presenter, contextPayload: contextPayload
        )
    }

    func messageSheetActions(for message: ChatMessage, from presenter: UIViewController?) -> [MessageActionSheet.Action] {
        LurosPluginUISlotManager.shared.messageSheetActions(for: message, from: presenter)
    }

    func performSlotAction(
        pluginID: String,
        surface: String,
        targetID: String,
        payload: JSONValue = .object([:]),
        from presenter: UIViewController? = nil
    ) async {
        await LurosPluginUISlotManager.shared.performSlotAction(
            pluginID: pluginID, surface: surface, targetID: targetID, payload: payload, from: presenter
        )
    }
}
