import SPIndicator
import Then
import UIKit

/// 以构建编号而非文件名选择，同版本的多次构建互不影响。
final class StorageBuildsController: TableController {
    private typealias Package = DistributionPackages.LocalPackage
    private struct Row: Equatable {
        let package: Package
        let selected: Bool
    }

    private lazy var dataSource = TableDataSource<String, String, Row>(
        tableView: tableView, identifier: { $0.package.artifactID },
    ) { table, _, row in
        let cell = table.dequeueReusableCell(withIdentifier: "local-build")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "local-build")
        let item = row.package
        var content = UIListContentConfiguration.subtitleCell()
        content.text = item.file.lastPathComponent
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        let date = item.createdAt.formatted(date: .numeric, time: .standard)
        content.secondaryText = [item.version, StorageController.format(item.bytes), item.configuration, item.bootstrap, date]
            .joined(separator: " · ")
        cell.contentConfiguration = content
        cell.accessoryType = row.selected ? .checkmark : .none
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = content.text
        cell.accessibilityValue = content.secondaryText
        cell.accessibilityTraits = row.selected ? [.button, .selected] : .button
        return cell
    }

    private var packages: [Package] = []
    private var selected = Set<String>()
    private var headers: [String: String] = [:]
    private var busy = false
    var onChange: (() -> Void)?

    init() {
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Builds")
        dataSource.headerTitle = { [weak self] id in self?.headers[id] }
        refreshControl = UIRefreshControl().then {
            $0.addAction(UIAction { [weak self] _ in self?.load() }, for: .valueChanged)
        }
        load()
    }

    private func load() {
        guard !busy else { refreshControl?.endRefreshing(); return }
        busy = true
        navigationItem.rightBarButtonItems = nil
        if packages.isEmpty { tableView.backgroundView = LoadingView() }
        Task { [weak self] in
            let projects = (try? await ProjectSummary.load(forceRefresh: true)) ?? []
            let result = try? await DistributionPackages.localPackages()
            guard let self else { return }
            busy = false
            refreshControl?.endRefreshing()
            selected.removeAll()
            packages = result ?? []
            headers.removeAll()
            for project in projects {
                if let id = project.projectID { headers[id] = project.displayTitle }
            }
            tableView.backgroundView = packages.isEmpty ? EmptyStateView(
                symbolName: "shippingbox",
                title: result == nil ? String(localized: "Unable to Read") : String(localized: "No verifiable build packages"),
                text: String(localized: "Only local packages matching build records are listed. Pull to refresh."),
            ) : nil
            show()
        }
    }

    private func show() {
        let groups = Dictionary(grouping: packages, by: \.projectID)
        let ids = groups.keys.sorted { (headers[$0] ?? $0) < (headers[$1] ?? $1) }
        dataSource.update(ids.map { id in
            let items = groups[id] ?? []
            if headers[id] == nil { headers[id] = id }
            return (id, items.map { Row(package: $0, selected: selected.contains($0.artifactID)) })
        }, reconfigure: true)
        guard !packages.isEmpty else { navigationItem.rightBarButtonItems = nil; return }
        let all = selected.count == packages.count
        let selectTitle = all ? String(localized: "Deselect All") : String(localized: "Select All")
        let select = UIBarButtonItem(primaryAction: UIAction(title: selectTitle) { [weak self] _ in
            guard let self, !busy else { return }
            selected = all ? [] : Set(packages.map(\.artifactID))
            show()
        })
        let deleteTitle = String(localized: "Delete (\(selected.count))")
        let delete = UIBarButtonItem(primaryAction: UIAction(title: deleteTitle) { [weak self] _ in
            self?.confirmDeletion()
        })
        delete.tintColor = .systemRed
        delete.isEnabled = !selected.isEmpty
        navigationItem.rightBarButtonItems = [delete, select]
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !busy, let id = dataSource.value(at: indexPath)?.package.artifactID else { return }
        if selected.remove(id) == nil { selected.insert(id) }
        show()
    }

    private func confirmDeletion() {
        let targets = packages.filter { selected.contains($0.artifactID) }
        guard !busy, !targets.isEmpty else { return }
        let size = StorageController.format(targets.reduce(Int64(0)) { $0 + $1.bytes })
        presentConfirmation(
            title: "Delete \(targets.count) selected build packages?",
            message: "Total: \(size). Only local packages and their artifact records will be deleted. Projects, logs and dSYMs will be kept. This cannot be undone.",
            confirmTitle: "删除", destructive: true,
        ) { [weak self] in
            guard let self, !busy else { return }
            busy = true
            navigationItem.rightBarButtonItems = nil
            let notify = onChange
            Task { [weak self] in
                let failed = await DistributionPackages.removeLocal(targets)
                notify?()
                guard let self else { return }
                busy = false
                load()
                if failed > 0 {
                    presentNotice(title: "Some build packages were not fully deleted", message: "Verification or deletion failed for \(failed) items. The list will reload.")
                } else {
                    SPIndicator.present(title: String(localized: "Deleted"), preset: .done, haptic: .success)
                }
            }
        }
    }
}
