import ApelinProtocol
import UIKit

/// 本插件当前原生插槽的详情，不冒充尚未接入的 HTML 资源面板。
@MainActor
final class PluginNativePanelController: UIViewController {
    private let binding: AgentPluginBinding
    private let scroll = UIScrollView()
    private let stack = UIStackView()

    init(binding: AgentPluginBinding) {
        self.binding = binding
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请指定插件实例身份") }
    deinit { NotificationCenter.default.removeObserver(self) }
    override func viewDidLoad() {
        super.viewDidLoad()
        title = "插件原生界面"
        view.backgroundColor = .systemGroupedBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "关闭", primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            if navigationController?.presentingViewController != nil { navigationController?.dismiss(animated: !UIAccessibility.isReduceMotionEnabled) }
            else { navigationController?.popViewController(animated: !UIAccessibility.isReduceMotionEnabled) }
        })
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical; stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll); scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -16),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -32)
        ])
        NotificationCenter.default.addObserver(self, selector: #selector(reloadPanel), name: .apelinPluginUIChanged, object: nil)
        reloadPanel()
    }
    @objc(apelin_reloadPluginPanel) private dynamic func reloadPanel() {
        for row in stack.arrangedSubviews { stack.removeArrangedSubview(row); row.removeFromSuperview() }
        let manager = PluginUISlotManager.shared
        let label = UILabel()
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.numberOfLines = 0
        label.text = "插件：\(binding.pluginID)\n以下内容为插件自述，不能代替本应用的审批和设置。"
        stack.addArrangedSubview(label)
        guard manager.canInteract, let instance = manager.current(binding) else {
            let ended = UILabel()
            ended.font = .preferredFont(forTextStyle: .body)
            ended.adjustsFontForContentSizeCategory = true
            ended.numberOfLines = 0
            ended.text = "此插件实例已停止、正在维护或界面暂停；旧控件已撤下，不会自动恢复执行。"
            stack.addArrangedSubview(ended)
            return
        }
        for item in instance.slots { stack.addArrangedSubview(PluginUIControlRow(instance: instance, item: item)) }
    }
}
