import UIKit

/// 从聊天标题打开的轻量历史选择器；搜索词会跨项目匹配会话标题、项目名和消息预览。
final class ChatHistorySheetController: UIViewController, UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate {
    private let runtime: ChatRuntime
    private let currentChatID: UUID?
    private let currentProjectName: String?
    private var allChats = false
    private var query = ""
    private var rows: [ChatSummary] = []

    var onSelect: ((ChatSummary) -> Void)?

    private let searchBar = UISearchBar()
    private let scope = UISegmentedControl(items: ["当前工作区", "全部聊天"])
    private let tableView = UITableView(frame: .zero, style: .insetGrouped)

    init(runtime: ChatRuntime, currentChatID: UUID?, currentProjectName: String?) {
        self.runtime = runtime
        self.currentChatID = currentChatID
        self.currentProjectName = currentProjectName
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init()") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "会话历史"
        view.backgroundColor = .systemGroupedBackground
        searchBar.placeholder = "搜索会话"
        searchBar.delegate = self
        scope.selectedSegmentIndex = 0
        scope.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.allChats = self.scope.selectedSegmentIndex == 1
            self.reload()
        }, for: .valueChanged)
        scope.isHidden = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "history")
        tableView.backgroundColor = .clear
        let header = UIStackView(arrangedSubviews: [scope, searchBar])
        header.axis = .vertical
        header.spacing = 8
        view.addSubview(header)
        view.addSubview(tableView)
        header.translatesAutoresizingMaskIntoConstraints = false
        tableView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            tableView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        NotificationCenter.default.addObserver(
            self, selector: #selector(previewsChanged(_:)), name: ChatRuntime.searchPreviewsChanged, object: nil,
        )
        reload()
    }

    @objc private func previewsChanged(_ note: Notification) {
        guard let source = note.object as? ChatRuntime, source === runtime, !query.isEmpty else { return }
        reload()
    }

    private func reload() {
        let searching = !query.isEmpty
        let pool = allChats
            ? runtime.summaries
            : runtime.summaries.filter { $0.projectName == currentProjectName }
        rows = pool.filter { summary in
            guard searching else { return true }
            let project = summary.projectName ?? "General Chat"
            return summary.displayTitle.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                || project.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                || runtime.searchPreview(for: summary.id).range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }.sorted { $0.lastInteraction > $1.lastInteraction }
        tableView.reloadData()
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        reload()
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection _: Int) -> Int { rows.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "history", for: indexPath)
        let summary = rows[indexPath.row]
        var content = UIListContentConfiguration.subtitleCell()
        content.text = summary.displayTitle
        content.secondaryText = "\(summary.projectName ?? "General Chat") · \(summary.lastInteraction.formatted(date: .abbreviated, time: .shortened))"
        content.textProperties.numberOfLines = 1
        content.secondaryTextProperties.numberOfLines = 1
        cell.contentConfiguration = content
        cell.accessoryType = summary.id == currentChatID ? .checkmark : .none
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = summary.displayTitle
        cell.accessibilityValue = content.secondaryText
        cell.accessibilityTraits = summary.id == currentChatID ? [.button, .selected] : .button
        return cell
    }

    func tableView(_: UITableView, didSelectRowAt indexPath: IndexPath) {
        let selected = rows[indexPath.row]
        dismiss(animated: true) { [onSelect] in onSelect?(selected) }
    }
}
