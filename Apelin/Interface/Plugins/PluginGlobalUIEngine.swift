import UIKit

/// 显式页面接点，不交换系统生命周期，不读取页面文字或改写现有控件。
@MainActor
final class PluginGlobalUIEngine: NSObject {
    static let shared = PluginGlobalUIEngine()
    private let pages = NSHashTable<UIViewController>.weakObjects()
    private var started = false
    private override init() { super.init() }
    @objc dynamic func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(self, selector: #selector(refreshPages), name: .apelinPluginUIChanged, object: nil)
    }
    @objc dynamic func attach(_ page: UIViewController) {
        guard page is ChatController || page is SettingsViewController else { return }
        pages.add(page)
        apply(to: page)
    }
    @objc(apelin_refreshPluginPages) private dynamic func refreshPages() {
        for page in pages.allObjects { apply(to: page) }
    }
    @objc(apelin_applyPluginPage:) private dynamic func apply(to page: UIViewController) {
        let screen = page is ChatController ? "ChatController" : "SettingsViewController"
        let manager = PluginUISlotManager.shared
        let slots = manager.items("navbar", screen: screen)
        for left in [false, true] {
            let old = left ? page.navigationItem.leftBarButtonItems : page.navigationItem.rightBarButtonItems
            let current = old ?? []
            let injected = current.compactMap { $0 as? PluginInjectedBarItem }
            let matching = slots.filter { ($0.1.position == "left") == left }.map { instance, item in
                PluginNavbarAction(instance: instance, item: item, busy: manager.isBusy(instance.binding.instanceID))
            }
            if matching.isEmpty && injected.isEmpty { continue }
            if injected.count == 1, current.last === injected[0], injected[0].actions == matching { continue }

            // 一枚明确标注插件来源的菜单，不挤掉应用自己的返回、停止、设置或实时活动按钮。
            var result = current.filter { !($0 is PluginInjectedBarItem) }
            if !matching.isEmpty {
                let actions = matching.map { action in
                    UIAction(title: "插件 · \(action.item.title)", image: PluginUIStyle.symbol(action.item.symbol),
                             attributes: action.busy ? [.disabled] : []) { [weak page] _ in
                        if action.item.hasTap { manager.perform(action.instance, item: action.item, from: page) }
                        else { manager.openPanel(binding: action.instance.binding, from: page) }
                    }
                }
                let item = PluginInjectedBarItem(image: UIImage(systemName: "puzzlepiece.extension"), menu: UIMenu(title: "插件自述操作", children: actions))
                item.actions = matching
                item.accessibilityLabel = "插件操作"
                result.append(item)
            }
            if left { page.navigationItem.leftBarButtonItems = result.isEmpty ? nil : result }
            else { page.navigationItem.rightBarButtonItems = result.isEmpty ? nil : result }
        }
    }
}

private struct PluginNavbarAction: Equatable {
    let instance: PluginUIInstance
    let item: PluginUIItem
    let busy: Bool
}

private final class PluginInjectedBarItem: UIBarButtonItem {
    var actions: [PluginNavbarAction] = []
}

/// 浮层仅在应用明确开放的内容区域内；外部触摸直接穿透，不拥有系统级窗口。
@MainActor
final class PluginOverlayHostView: UIView {
    private var childrenByKey: [String: PluginOverlayControl] = [:]
    private var centers: [String: CGPoint] = [:]
    private var screen = ""
    private var allowsOverlays = false
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isHidden = true
        accessibilityElementsHidden = true
        NotificationCenter.default.addObserver(self, selector: #selector(reloadOverlays), name: .apelinPluginUIChanged, object: nil)
    }
    deinit { NotificationCenter.default.removeObserver(self) }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定本应用的浮层区域") }
    @objc dynamic func show(screen: String, allowed: Bool) {
        allowsOverlays = allowed
        if self.screen != screen {
            self.screen = screen
            reloadOverlays()
        } else {
            updateVisibility()
        }
    }
    @objc(apelin_reloadPluginOverlays) private dynamic func reloadOverlays() {
        // 暂离前台或进入审批时只隐藏，保留同一实例的拖动位置。
        guard PluginUISlotManager.shared.canInteract else { updateVisibility(); return }
        let entries = PluginUISlotManager.shared.items("overlay", screen: screen)
        let keys = Set(entries.map { "\($0.0.binding.instanceID.uuidString):\($0.1.id)" })
        centers = centers.filter { keys.contains($0.key) }
        for key in Array(childrenByKey.keys) where !keys.contains(key) {
            childrenByKey.removeValue(forKey: key)?.removeFromSuperview()
        }
        for (instance, item) in entries {
            let key = "\(instance.binding.instanceID.uuidString):\(item.id)"
            if let existing = childrenByKey[key] {
                if existing.item == item {
                    existing.instance = instance
                    continue
                }
                existing.removeFromSuperview()
            }
            let row = PluginOverlayControl(instance: instance, item: item)
            row.onMove = { [weak self] point in self?.centers[key] = point }
            addSubview(row); childrenByKey[key] = row
        }
        updateVisibility()
        setNeedsLayout()
    }
    @objc private dynamic func updateVisibility() {
        isHidden = !allowsOverlays || !PluginUISlotManager.shared.canInteract || childrenByKey.isEmpty
        accessibilityElementsHidden = isHidden
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        for (key, row) in childrenByKey {
            let item = row.item
            let width = min(bounds.width, CGFloat(item.width ?? (item.kind == "ring" || item.kind == "button" ? 56 : 180)))
            let height = min(bounds.height, CGFloat(item.height ?? 56))
            row.bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let anchor = item.anchor ?? "bottomRight"
            let x: CGFloat = anchor.hasSuffix("Left") ? width / 2 + 8 : anchor.hasSuffix("Center") ? bounds.midX : bounds.width - width / 2 - 8
            let y: CGFloat = anchor.hasPrefix("top") ? height / 2 + 8 : bounds.height - height / 2 - 8
            row.center = clamped(centers[key] ?? CGPoint(x: x + CGFloat(item.offsetX ?? 0), y: y - CGFloat(item.offsetY ?? 0)), size: row.bounds.size)
        }
    }
    @objc dynamic func clamped(_ point: CGPoint, size: CGSize) -> CGPoint {
        CGPoint(x: min(max(size.width / 2, point.x), max(size.width / 2, bounds.width - size.width / 2)),
                y: min(max(size.height / 2, point.y), max(size.height / 2, bounds.height - size.height / 2)))
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, PluginUISlotManager.shared.canInteract else { return nil }
        for row in childrenByKey.values {
            if let hit = row.hitTest(convert(point, to: row), with: event) { return hit }
        }
        return nil
    }
}

@MainActor
private final class PluginOverlayControl: UIControl {
    let item: PluginUIItem
    fileprivate var instance: PluginUIInstance
    private let label = UILabel()
    private var ring: PluginUIProgressRing?
    @objc dynamic var onMove: ((CGPoint) -> Void)?
    init(instance: PluginUIInstance, item: PluginUIItem) {
        self.instance = instance; self.item = item
        super.init(frame: .zero)
        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = 16; layer.borderWidth = 1
        layer.borderColor = PluginUIStyle.color(item.color).cgColor
        clipsToBounds = true
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = "插件 · \(item.title)"
        accessibilityValue = item.progress.map { "\(Int(($0 * 100).rounded()))%" } ?? item.text
        label.text = item.text ?? item.title
        label.font = .preferredFont(forTextStyle: .caption1)
        label.adjustsFontForContentSizeCategory = true
        label.textAlignment = .center; label.numberOfLines = 2
        label.isUserInteractionEnabled = false; label.isAccessibilityElement = false
        if item.kind == "ring" {
            let circle = PluginUIProgressRing(progress: item.progress ?? 0, color: PluginUIStyle.color(item.color))
            ring = circle; addSubview(circle)
        }
        addSubview(label)
        addAction(UIAction { [weak self] _ in self?.activate() }, for: .touchUpInside)
        if item.draggable != false { addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))) }
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定插件浮层快照") }
    override func layoutSubviews() { super.layoutSubviews(); ring?.frame = bounds.insetBy(dx: 3, dy: 3); label.frame = bounds.insetBy(dx: 8, dy: 8) }
    @objc(apelin_activatePluginOverlay) private dynamic func activate() {
        guard let host = superview as? PluginOverlayHostView, !host.isHidden else { return }
        let manager = PluginUISlotManager.shared
        let presenter = PluginUIStyle.presenter(for: self)
        if item.hasTap { manager.perform(instance, item: item, from: presenter) }
        else { manager.openPanel(binding: instance.binding, from: presenter) }
    }
    @objc(apelin_dragPluginOverlay:) private dynamic func drag(_ gesture: UIPanGestureRecognizer) {
        guard let host = superview as? PluginOverlayHostView, !host.isHidden else { return }
        let delta = gesture.translation(in: host)
        gesture.setTranslation(.zero, in: host)
        center = host.clamped(CGPoint(x: center.x + delta.x, y: center.y + delta.y), size: bounds.size)
        if gesture.state == .ended || gesture.state == .cancelled { onMove?(center) }
    }
}
