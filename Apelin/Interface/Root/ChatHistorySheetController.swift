import UIKit

/// 同一张面板：雷达跨项目列出其他活跃会话，历史保留自己的搜索词和工作区范围。
final class ChatHistorySheetController: UIViewController, UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate {
    enum Page: Int { case radar, history }

    private struct Section: Equatable {
        let title: String?
        let rows: [ChatSummary]
    }

    private let runtime: ChatRuntime
    private let currentChatID: UUID?
    private let currentProjectName: String?
    private var page: Page
    private var signals: [UUID: ChatRuntime.RadarState]
    @objc dynamic private var allChats = false
    @objc dynamic private var query = ""
    private var sections: [Section] = []
    @objc dynamic var onSelect: ((UUID) -> Void)?

    private let tabs = UISegmentedControl(items: [String(localized: "Chat Radar"), String(localized: "Chat History")])
    private let searchBar = UISearchBar()
    private let scope = UISegmentedControl(items: [String(localized: "Current Workspace"), String(localized: "All Chats")])
    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let emptyLabel = UILabel()

    init(runtime: ChatRuntime, currentChatID: UUID?, currentProjectName: String?,
         page: Page, signals: [UUID: ChatRuntime.RadarState]) {
        self.runtime = runtime
        self.currentChatID = currentChatID
        self.currentProjectName = currentProjectName
        self.page = page
        self.signals = signals
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init()") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        navigationItem.titleView = tabs
        tabs.selectedSegmentIndex = page.rawValue
        tabs.addAction(UIAction { [weak self] _ in
            guard let self, let next = Page(rawValue: self.tabs.selectedSegmentIndex) else { return }
            self.page = next
            self.applyPage()
        }, for: .valueChanged)
        searchBar.placeholder = String(localized: "Search chats")
        searchBar.searchBarStyle = .minimal
        searchBar.delegate = self
        scope.selectedSegmentIndex = 0
        scope.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.allChats = self.scope.selectedSegmentIndex == 1
            self.reload()
        }, for: .valueChanged)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "history")
        tableView.backgroundColor = .clear
        tableView.keyboardDismissMode = .onDrag
        emptyLabel.font = .preferredFont(forTextStyle: .body)
        emptyLabel.adjustsFontForContentSizeCategory = true
        emptyLabel.textAlignment = .center
        emptyLabel.numberOfLines = 0
        emptyLabel.textColor = .secondaryLabel
        let header = UIStackView(arrangedSubviews: [searchBar, scope])
        header.axis = .vertical
        header.spacing = 4
        view.addSubview(header)
        view.addSubview(tableView)
        header.translatesAutoresizingMaskIntoConstraints = false
        tableView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            tableView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor)
        ])
        NotificationCenter.default.addObserver(
            self, selector: #selector(previewsChanged(_:)), name: ChatRuntime.searchPreviewsChanged, object: nil
        )
        applyPage()
    }

    @objc dynamic private func applyPage() {
        if page == .radar { searchBar.resignFirstResponder() }
        searchBar.isHidden = page == .radar
        scope.isHidden = page == .radar
        reload(force: true)
        tableView.setContentOffset(CGPoint(x: 0, y: -tableView.adjustedContentInset.top), animated: false)
    }

    /// 实时更新不重建搜索控件，也不碰输入中的文字。
    func update(_ signals: [UUID: ChatRuntime.RadarState], summariesChanged: Bool) {
        let changed = self.signals != signals
        self.signals = signals
        guard isViewLoaded, changed || summariesChanged else { return }
        reload(force: changed)
    }

    @objc dynamic private func previewsChanged(_ note: Notification) {
        guard let source = note.object as? ChatRuntime, source === runtime, !query.isEmpty, page == .history else { return }
        reload()
    }

    private func matchesHistory(_ summary: ChatSummary) -> Bool {
        guard allChats || summary.projectName == currentProjectName else { return false }
        guard !query.isEmpty else { return true }
        let project = summary.projectName ?? String(localized: "General Chat")
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return summary.displayTitle.range(of: query, options: options) != nil
            || project.range(of: query, options: options) != nil
            || (summary.projectName == nil && "General Chat".range(of: query, options: options) != nil)
            || runtime.searchPreview(for: summary.id).range(of: query, options: options) != nil
    }

    @objc dynamic private func reload(force: Bool = false) {
        let waiting = signals.values.filter { $0 != .working }.count
        let radar = String(localized: "Chat Radar")
        tabs.setTitle(waiting == 0 ? radar : "\(radar) (\(waiting))", forSegmentAt: Page.radar.rawValue)
        let showingRadar = page == .radar
        let rows = runtime.summaries.filter { summary in
            showingRadar ? signals[summary.id] != nil : matchesHistory(summary)
        }.sorted {
            if $0.lastInteraction != $1.lastInteraction { return $0.lastInteraction > $1.lastInteraction }
            return $0.id.uuidString < $1.id.uuidString
        }
        var next: [Section] = []
        if showingRadar {
            let pending = rows.filter { signals[$0.id] != .working }
            let working = rows.filter { signals[$0.id] == .working }
            if !pending.isEmpty { next.append(Section(title: String(localized: "Needs Input"), rows: pending)) }
            if !working.isEmpty { next.append(Section(title: String(localized: "In Progress"), rows: working)) }
            emptyLabel.text = String(localized: "No other active chats.")
        } else {
            if !rows.isEmpty { next.append(Section(title: nil, rows: rows)) }
            emptyLabel.text = query.isEmpty ? String(localized: "No Conversations") : String(localized: "No Results")
        }
        guard force || next != sections else { return }
        sections = next
        tableView.backgroundView = rows.isEmpty ? emptyLabel : nil
        tableView.reloadData()
    }

    @objc dynamic func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        reload()
    }

    @objc dynamic func searchBarSearchButtonClicked(_ searchBar: UISearchBar) { searchBar.resignFirstResponder() }

    @objc dynamic func numberOfSections(in tableView: UITableView) -> Int { sections.count }

    @objc dynamic func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        sections[section].title
    }

    @objc dynamic func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        sections[section].rows.count
    }

    @objc dynamic func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "history", for: indexPath)
        let summary = sections[indexPath.section].rows[indexPath.row]
        let branch = summary.titlePresentation.branchNumber.map { String(localized: "Branch \($0)") }
        var content = UIListContentConfiguration.subtitleCell()
        content.text = [summary.displayTitle, branch].compactMap { $0 }.joined(separator: " · ")
        var details = [summary.projectName ?? String(localized: "General Chat")]
        if let state = signals[summary.id] {
            switch state {
            case .question:
                details.insert(String(localized: "Answer Needed"), at: 0)
                content.image = UIImage(systemName: "questionmark.bubble.fill")
            case .approval:
                details.insert(String(localized: "Waiting for Approval"), at: 0)
                content.image = UIImage(systemName: "hand.raised.fill")
            case .working:
                details.insert(String(localized: "Working…"), at: 0)
                content.image = UIImage(systemName: "waveform.path.ecg")
            }
            content.imageProperties.tintColor = state == .working ? view.tintColor : .systemOrange
        }
        if page == .history {
            details.append(summary.lastInteraction.formatted(date: .abbreviated, time: .shortened))
        }
        content.secondaryText = details.joined(separator: " · ")
        content.textProperties.numberOfLines = 2
        content.secondaryTextProperties.numberOfLines = 2
        cell.contentConfiguration = content
        cell.accessoryType = summary.id == currentChatID ? .checkmark : .none
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = content.text
        cell.accessibilityValue = content.secondaryText
        cell.accessibilityTraits = summary.id == currentChatID ? [.button, .selected] : .button
        return cell
    }

    @objc dynamic func tableView(_: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard sections.indices.contains(indexPath.section),
              sections[indexPath.section].rows.indices.contains(indexPath.row) else { return }
        let id = sections[indexPath.section].rows[indexPath.row].id
        dismiss(animated: true) { [onSelect] in onSelect?(id) }
    }
}
