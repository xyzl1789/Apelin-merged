import ApelinProtocol
import UIKit

extension Notification.Name {
    static let apelinPluginUIChanged = Notification.Name("com.xyzl.apelin.plugins.ui-changed")
}

/// 只展示监督器推送的内存实例；不读磁盘镜像、不启动脚本、不拥有会话操作。
@MainActor
final class PluginUISlotManager: NSObject {
    static let shared = PluginUISlotManager()
    private(set) var instances: [PluginUIInstance] = []
    private var generation: UInt64 = 0
    private var started = false
    private var visible = false
    private var blocked = false
    private var resumeTicket = UUID()
    private var pending = Set<UUID>()
    private var jobs: [UUID: Task<Void, Never>] = [:]

    private override init() { super.init() }

    @objc dynamic func start() {
        guard !started else { return }
        started = true
        visible = UIApplication.shared.applicationState == .active
        NotificationCenter.default.addObserver(self, selector: #selector(suspendUI), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(resumeUI), name: UIApplication.didBecomeActiveNotification, object: nil)
        PluginGlobalUIEngine.shared.start()
    }

    func replace(_ next: [PluginUIInstance], generation incoming: UInt64) {
        guard incoming > generation else { return }
        generation = incoming
        guard next.count <= 4, Set(next.map { $0.binding.pluginID }).count == next.count else {
            instances = []; changed(); return
        }
        let ordered = next.sorted { $0.binding.pluginID < $1.binding.pluginID }
        guard ordered != instances else { return }
        instances = ordered
        // 运行中的一次性调用自然收尾；不能因它刚移除最后一个自有控件，就取消并撤销整个插件。
        // 停用已由监督 actor 在 I/O 之前设栅栏；迟到 UI 返回只会被下方绑定检查丢弃。
        changed()
    }

    @objc(apelin_suspendPluginUI) private dynamic func suspendUI() {
        resumeTicket = UUID()
        visible = false
        changed()
    }
    @objc(apelin_resumePluginUI) private dynamic func resumeUI() {
        let ticket = UUID(); resumeTicket = ticket
        visible = false; changed()
        Task { [weak self] in
            await PluginSupervisor.shared.refreshUI()
            guard let self, resumeTicket == ticket, UIApplication.shared.applicationState == .active else { return }
            visible = true; changed()
        }
    }
    @objc dynamic func setInteractionBlocked(_ value: Bool) {
        guard blocked != value else { return }
        blocked = value; changed()
    }
    @objc dynamic private func changed() {
        NotificationCenter.default.post(name: .apelinPluginUIChanged, object: self)
    }
    @objc dynamic var canInteract: Bool { visible && !blocked }
    @objc dynamic func isBusy(_ id: UUID) -> Bool { pending.contains(id) }

    func current(_ binding: AgentPluginBinding) -> PluginUIInstance? {
        instances.first { $0.binding == binding }
    }
    func items(_ surface: String, screen: String? = nil, slot: String? = nil) -> [(PluginUIInstance, PluginUIItem)] {
        guard canInteract else { return [] }
        return instances.flatMap { instance in
            instance.slots.filter { item in
                item.surface == surface && (slot == nil || item.slot == slot) &&
                    (screen == nil || item.screen == nil || item.screen == "*" || item.screen == screen)
            }.map { (instance, $0) }
        }.sorted { lhs, rhs in
            if lhs.1.order != rhs.1.order { return (lhs.1.order ?? 0) < (rhs.1.order ?? 0) }
            return (lhs.0.binding.pluginID, lhs.1.id) < (rhs.0.binding.pluginID, rhs.1.id)
        }
    }

    /// 同名的多个插件一律不参与匹配，避免按加载先后执行另一插件。
    var commands: [PluginCommandItem] {
        let candidates = items("command").filter { $0.1.hasTap }.map {
            PluginCommandItem(binding: $0.0.binding, revision: $0.0.revision, item: $0.1)
        }
        let groups = Dictionary(grouping: candidates, by: { $0.item.id.lowercased() })
        return groups.values.compactMap { $0.count == 1 ? $0.first : nil }
            .sorted { $0.item.id < $1.item.id }
    }

    /// 只有用户真正发送命令后才执行；不附带会话、路径、页面内容或审批信息。
    @discardableResult
    func performCommand(_ command: PluginCommandItem, arguments: String, from presenter: UIViewController,
                        completion: @escaping @MainActor (Bool) -> Void) -> Bool {
        let id = command.binding.instanceID
        guard arguments.utf8.count <= 4096, canInteract, !pending.contains(id), jobs.count < 4,
              let current = current(command.binding), current.revision == command.revision,
              current.slots.contains(command.item), command.item.surface == "command", command.item.hasTap,
              safePresenter(presenter) != nil,
              let data = try? JSONSerialization.data(withJSONObject: ["args": arguments]),
              let payload = String(data: data, encoding: .utf8) else { return false }
        pending.insert(id); changed()
        jobs[id] = Task { [weak self, weak presenter] in
            guard let self else { completion(false); return }
            var succeeded = false
            defer { jobs.removeValue(forKey: id); pending.remove(id); changed(); completion(succeeded) }
            do {
                guard canInteract, self.current(command.binding)?.revision == command.revision,
                      safePresenter(presenter) != nil else { return }
                let result = try await PluginSupervisor.shared.invokeUI(command.binding, revision: command.revision,
                    surface: "command", target: command.item.id, payloadJSON: payload)
                guard !Task.isCancelled, canInteract, let latest = self.current(command.binding),
                      latest.revision == result.instance.revision else { return }
                succeeded = true
                showResponse(result.responseJSON, binding: command.binding, from: presenter)
            } catch {
                guard canInteract, self.current(command.binding) != nil else { return }
                showNotice("插件命令未完成", message: "实例已失效或调用被拒绝，不会自动重试。", from: presenter)
            }
        }
        return true
    }

    func perform(_ instance: PluginUIInstance, item: PluginUIItem, value: Bool? = nil, from presenter: UIViewController? = nil) {
        let id = instance.binding.instanceID
        guard canInteract, !pending.contains(id), jobs.count < 4,
              let current = current(instance.binding), current.revision == instance.revision,
              current.slots.contains(item), value == nil ? item.hasTap : item.hasToggle,
              safePresenter(presenter) != nil else { return }
        pending.insert(id); changed()
        jobs[id] = Task { [weak self, weak presenter] in
            guard let self else { return }
            defer { jobs.removeValue(forKey: id); pending.remove(id); changed() }
            do {
                guard canInteract, self.current(instance.binding)?.revision == instance.revision, safePresenter(presenter) != nil else { return }
                let payload = value.map { $0 ? "{\"value\":true}" : "{\"value\":false}" } ?? "{}"
                let result = try await PluginSupervisor.shared.invokeUI(instance.binding, revision: instance.revision,
                    surface: value == nil ? item.surface : "settingsToggle", target: item.id, payloadJSON: payload)
                guard !Task.isCancelled, canInteract, let latest = self.current(instance.binding),
                      latest.revision == result.instance.revision else { return }
                // 模型只能由监督器的 generation 推入；此回调不把旧结果重新放回列表。
                showResponse(result.responseJSON, binding: instance.binding, from: presenter)
            } catch {
                guard canInteract, self.current(instance.binding) != nil else { return }
                showNotice("插件交互未完成", message: "实例已过期、撤销或失去隔离证据；不会自动重试。", from: presenter)
            }
        }
    }

    @objc dynamic func menuItems(slot: String, from presenter: UIViewController?) -> [UIMenuElement] {
        let entries = items("menu", slot: slot)
        guard !entries.isEmpty else { return [] }
        let actions = entries.map { instance, item in
            UIAction(title: "插件 · \(item.title)", image: PluginUIStyle.symbol(item.symbol),
                     attributes: isBusy(instance.binding.instanceID) ? [.disabled] : []) { [weak self, weak presenter] _ in
                self?.perform(instance, item: item, from: presenter)
            }
        }
        return [UIMenu(title: "插件自述操作", children: actions)]
    }

    @objc dynamic func openPanel(pluginID: String, from presenter: UIViewController?) {
        guard canInteract, let instance = instances.first(where: { $0.binding.pluginID == pluginID }) else { return }
        openPanel(binding: instance.binding, from: presenter)
    }
    func openPanel(binding: AgentPluginBinding, from presenter: UIViewController?) {
        guard current(binding) != nil, let presenter = safePresenter(presenter) else { return }
        let panel = PluginNativePanelController(binding: binding)
        if let nav = presenter.navigationController {
            nav.pushViewController(panel, animated: !UIAccessibility.isReduceMotionEnabled)
        } else {
            presenter.present(UINavigationController(rootViewController: panel), animated: !UIAccessibility.isReduceMotionEnabled)
        }
    }
    func openHTMLPanel(binding: AgentPluginBinding, from candidate: UIViewController?) {
        Task { [weak self, weak candidate] in
            guard let self else { return }
            do {
                try await self.presentHTMLPanel(binding: binding, from: candidate)
            } catch is CancellationError {
            } catch {
                self.showNotice(String(localized: "Plugin Error"), message: error.localizedDescription, from: candidate)
            }
        }
    }
    func presentHTMLPanel(binding: AgentPluginBinding, from candidate: UIViewController?) async throws {
        try Task.checkCancellation()
        guard canInteract, current(binding) != nil, let candidate = safePresenter(candidate) else {
            throw PluginUIInstance.invalid
        }
        guard let panel = await PluginSupervisor.shared.htmlPanel(binding) else {
            throw PluginUIInstance.invalid
        }
        try Task.checkCancellation()
        guard canInteract, current(binding) != nil, let presenter = safePresenter(candidate) else {
            throw PluginUIInstance.invalid
        }
        let controller = PluginWebPanelController(panel: panel)
        if let nav = presenter.navigationController {
            nav.pushViewController(controller, animated: !UIAccessibility.isReduceMotionEnabled)
        } else {
            presenter.present(UINavigationController(rootViewController: controller), animated: !UIAccessibility.isReduceMotionEnabled)
        }
    }
    private func showResponse(_ json: String, binding: AgentPluginBinding, from presenter: UIViewController?) {
        guard let value = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return }
        if value["openPanel"] as? Bool == true { openPanel(binding: binding, from: presenter); return }
        if let message = value["message"] as? String, !message.isEmpty {
            showNotice(value["title"] as? String ?? "插件回应（自述）", message: message, from: presenter)
        }
    }
    @objc dynamic private func showNotice(_ title: String, message: String, from presenter: UIViewController?) {
        guard let presenter = safePresenter(presenter) else { return }
        let alert = UIAlertController(title: "插件 · \(title)", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "知道了", style: .cancel))
        presenter.present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    @objc dynamic private func safePresenter(_ candidate: UIViewController?) -> UIViewController? {
        guard canInteract, var candidate else { return nil }
        // 侧栏只把用户的明确点击交给详情列，不在侧栏压入另一套导航。
        if candidate is SidebarController {
            var parent = candidate.parent
            while let value = parent, !(value is RootInterfaceController) { parent = value.parent }
            guard let root = parent as? RootInterfaceController, let top = root.navigator.topViewController else { return nil }
            candidate = top
        }
        guard candidate.viewIfLoaded?.window != nil, candidate.presentedViewController == nil,
              candidate.navigationController.map({ $0.visibleViewController === candidate }) ?? true,
              candidate.navigationController?.presentedViewController == nil,
              candidate is ChatController || candidate is SettingsViewController || candidate is PluginDetailController || candidate is PluginNativePanelController || candidate is PluginWebPanelController else { return nil }
        return candidate
    }
}
