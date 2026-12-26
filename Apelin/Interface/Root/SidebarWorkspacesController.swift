import SnapKit
import Then
import UIKit

/// The first page of the sidebar: the workspaces, newest activity first, as
/// aimini's workspace tab lists them, with the way to make another above the
/// list.
///
/// General Chat is here too, last: Apelin keeps conversations no project
/// holds, and aimini has nowhere else to put them.
final class SidebarWorkspacesController: UIViewController {
    /// What a tap picks: a project, or nil for General Chat.
    var onPick: ((ProjectSummary?) -> Void)?
    var onCreate: (() -> Void)?
    var onRename: ((ProjectSummary) -> Void)?
    var onDelete: ((ProjectSummary) -> Void)?

    private enum Row: Hashable {
        case general
        case project(String)
    }

    private var projects: [ProjectSummary] = []
    private var current: ProjectSummary?
    private var activity = ChatWorkspaceActivity([])
    weak var icons: ChatActivityIndex?

    private lazy var newButton = UIButton(configuration: .plain()).then {
        var configuration = UIButton.Configuration.plain()
        configuration.title = String(localized: "New Workspace")
        configuration.image = UIImage(systemName: "plus")
        configuration.imagePadding = 6
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
        $0.configuration = configuration
        $0.titleLabel?.font = UIFont.preferredFont(forTextStyle: .subheadline)
        $0.setContentHuggingPriority(.required, for: .horizontal)
        $0.addAction(
            UIAction { [weak self] _ in self?.onCreate?() },
            for: .touchUpInside,
        )
    }

    private let tableView = FirstFillTableView(frame: .zero, style: .insetGrouped).then {
        $0.backgroundColor = .clear
        $0.register(WorkspaceActivityCell.self, forCellReuseIdentifier: "workspace")
        $0.selectionFollowsFocus = false
        // No empty state: General Chat is always here, so the list is never
        // empty, and a sentence under a full list is only noise.
    }

    private lazy var dataSource = SwipeableTableDataSource<Int, Row>(
        tableView: tableView,
    ) { [unowned self] tableView, indexPath, row in
        let cell = tableView.dequeueReusableCell(withIdentifier: "workspace", for: indexPath)
        configure(cell, for: row)
        return cell
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        view.addSubview(newButton)
        view.addSubview(tableView)
        newButton.snp.makeConstraints { x in
            x.top.equalToSuperview().offset(4)
            x.trailing.equalToSuperview().offset(-16)
            x.height.equalTo(28)
        }
        tableView.snp.makeConstraints { x in
            x.top.equalTo(newButton.snp.bottom).offset(4)
            x.leading.trailing.bottom.equalToSuperview()
        }

        tableView.delegate = self
        dataSource.defaultRowAnimation = .fade
        // 只有项目目录和真实排序时间到齐才填入首批行；不先铺空表或默认顺序。
    }

    func showProjectsUnavailable() {
        tableView.backgroundView = EmptyStateView(
            symbolName: "folder.badge.questionmark",
            text: String(localized: "Projects Unavailable"),
        )
    }

    func update(projects: [ProjectSummary], current: ProjectSummary?, activity nextActivity: ChatWorkspaceActivity) {
        let changedProjects = self.projects != projects
        let changedRows = changedProjects ? Self.changedRows(from: self.projects, to: projects) : []
        if isViewLoaded, !changedProjects, self.activity == nextActivity,
           !dataSource.snapshot().itemIdentifiers.isEmpty {
            // 只变更选中项目时更新高亮，不重新排序和重载所有项目行。
            self.current = current
            selectCurrent()
            return
        }
        self.projects = projects
        self.current = current
        self.activity = nextActivity
        guard isViewLoaded else { return }
        if changedProjects || dataSource.snapshot().itemIdentifiers.isEmpty {
            applySnapshot(reloading: changedRows)
        } else {
            // 计数和工具变化只更新可见附件，不能用整表重载打断轮换及完成回弹。
            refreshActivityRows()
            if dataSource.snapshot().itemIdentifiers != Self.order(projects: projects, activity: activity) {
                applySnapshot()
            } else { selectCurrent() }
        }
    }

    /// 行以文件夹名为身份，改名只换显示名而不换行：不重新配置，
    /// 屏幕上那一行会一直写着旧名字，直到一次与它无关的刷新。
    private static func changedRows(from old: [ProjectSummary], to new: [ProjectSummary]) -> Set<String> {
        let previous = Dictionary(old.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(new.compactMap { summary in
            guard let earlier = previous[summary.name], earlier != summary else { return nil }
            return summary.name
        })
    }

    private func applySnapshot(reloading names: Set<String> = []) {
        var snapshot = NSDiffableDataSourceSnapshot<Int, Row>()
        snapshot.appendSections([0])
        let rows = Self.order(projects: projects, activity: activity)
        snapshot.appendItems(rows, toSection: 0)
        if !names.isEmpty {
            // 只重配内容变了的行：正在滑动的其他行和它们的辅助视图不受打扰。
            let existing = dataSource.snapshot().itemIdentifiers
            snapshot.reloadItems(rows.filter { row in
                guard case let .project(name) = row else { return false }
                return names.contains(name) && existing.contains(row)
            })
        }
        if !tableView.isFilled {
            dataSource.applyFirst(snapshot, to: tableView) { [weak self] in
                self?.tableView.backgroundView = nil
                self?.selectCurrent()
            }
        } else {
            dataSource.applyChange(snapshot, to: tableView, animated: false) { [weak self] in
                self?.selectCurrent()
            }
        }
    }

    /// Newest activity first, as aimini sorts: a workspace whose last
    /// conversation is recent comes before one never opened, and the names
    /// break the ties.
    private static func order(projects: [ProjectSummary], activity: ChatWorkspaceActivity) -> [Row] {
        let latest = activity.latest
        let sorted = projects.sorted { left, right in
            let leftTime = latest[left.name] ?? .distantPast
            let rightTime = latest[right.name] ?? .distantPast
            if leftTime != rightTime { return leftTime > rightTime }
            return left.displayTitle.localizedStandardCompare(right.displayTitle) == .orderedAscending
        }
        return [.general] + sorted.map { .project($0.name) }
    }

    private func selectCurrent() {
        let row: Row = current.map { .project($0.name) } ?? .general
        guard let indexPath = dataSource.indexPath(for: row) else { return }
        tableView.selectRow(at: indexPath, animated: false, scrollPosition: .none)
    }

    private func configure(_ cell: UITableViewCell, for row: Row) {
        let summary = project(for: row)
        var content = UIListContentConfiguration.subtitleCell()
        content.imageProperties.maximumSize = CGSize(width: 28, height: 28)
        content.imageProperties.reservedLayoutSize = CGSize(width: 28, height: 28)
        content.imageProperties.cornerRadius = 7
        switch row {
        case .general:
            content.text = String(localized: "General Chat")
            content.secondaryText = String(localized: "Conversations outside any workspace")
            content.image = UIImage(systemName: "bubble.left.and.bubble.right")
            content.imageProperties.tintColor = .secondaryLabel
        case .project:
            content.text = summary?.displayTitle
            content.secondaryText = summary.map { "projects/\($0.name)" }
            content.image = summary.flatMap { ProjectIcon.image(for: $0) }
        }
        content.textProperties.font = UIFont.preferredFont(forTextStyle: .body)
        content.secondaryTextProperties.font = UIFont.preferredFont(forTextStyle: .footnote)
        content.secondaryTextProperties.color = .secondaryLabel
        if let target = cell as? WorkspaceActivityCell {
            target.install(content)
            updateActivity(target, row: row)
        }
    }

    private func updateActivity(_ cell: WorkspaceActivityCell, row: Row) {
        let name: String?
        switch row {
        case .general: name = nil
        case let .project(project): name = project
        }
        cell.update(icons?.projects[name] ?? [], count: activity.running[name] ?? 0) { runningChip(for: row) }
    }

    @objc dynamic func refreshActivityRows() {
        guard isViewLoaded else { return }
        for case let cell as WorkspaceActivityCell in tableView.visibleCells {
            guard let path = tableView.indexPath(for: cell), let row = dataSource.itemIdentifier(for: path) else { continue }
            updateActivity(cell, row: row)
        }
    }

    /// How many of the workspace's conversations are working, as aimini's
    /// chip says; nil when none is.
    private func runningChip(for row: Row) -> UIView? {
        let name: String? = switch row {
        case .general: nil
        case let .project(name): name
        }
        let count = activity.running[name] ?? 0
        guard count > 0 else { return nil }
        let label = UILabel()
        label.text = "\(count)"
        label.font = UIFont.preferredFont(forTextStyle: .caption1)
        label.textColor = .label
        label.textAlignment = .center
        label.sizeToFit()
        let height = max(22, ceil(label.bounds.height) + 4)
        let width = max(height, ceil(label.bounds.width) + 14)
        // UITableView sizes an accessory from its frame, not constraints
        // inside a zero-sized container. Reserve room for every digit.
        let capsule = UIView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        capsule.backgroundColor = .tertiarySystemFill
        capsule.layer.cornerRadius = height / 2
        capsule.layer.cornerCurve = .continuous
        label.frame = capsule.bounds
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        capsule.addSubview(label)
        capsule.isAccessibilityElement = true
        capsule.accessibilityLabel = String(localized: "\(count) working")
        return capsule
    }

    private func project(for row: Row) -> ProjectSummary? {
        guard case let .project(name) = row else { return nil }
        return projects.first { $0.name == name }
    }
}

extension SidebarWorkspacesController: UITableViewDelegate {
    func tableView(_: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let row = dataSource.itemIdentifier(for: indexPath) else { return }
        switch row {
        case .general:
            onPick?(nil)
        case .project:
            guard let summary = project(for: row) else { return }
            onPick?(summary)
        }
    }

    /// A workspace's folder is its identity; a swipe can only take the whole
    /// thing away, which asks first.
    func tableView(
        _: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath,
    ) -> UISwipeActionsConfiguration? {
        guard let row = dataSource.itemIdentifier(for: indexPath), let summary = project(for: row) else {
            return UISwipeActionsConfiguration(actions: [])
        }
        let delete = UIContextualAction(
            style: .destructive,
            title: String(localized: "Delete"),
        ) { [weak self] _, _, completion in
            completion(false)
            self?.onDelete?(summary)
        }
        delete.image = UIImage(systemName: "trash.fill")
        return UISwipeActionsConfiguration(actions: [delete])
    }

    func tableView(
        _: UITableView,
        contextMenuConfigurationForRowAt indexPath: IndexPath,
        point _: CGPoint,
    ) -> UIContextMenuConfiguration? {
        guard let row = dataSource.itemIdentifier(for: indexPath), let summary = project(for: row) else {
            return nil
        }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [
                UIAction(title: String(localized: "Rename…"), image: UIImage(systemName: "pencil")) { [weak self] _ in
                    self?.onRename?(summary)
                },
                UIAction(
                    title: String(localized: "Delete"),
                    image: UIImage(systemName: "trash"),
                    attributes: .destructive,
                ) { [weak self] _ in
                    self?.onDelete?(summary)
                },
            ])
        }
    }
}
