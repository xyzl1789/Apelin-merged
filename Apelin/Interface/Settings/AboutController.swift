import UIKit

/// Settings ▸ About: the app version and its logs and open-source licenses.
final class AboutController: TableController {
    private enum Row: Hashable {
        case version
        case logs
        case licenses
    }

    private lazy var dataSource = TableDataSource<Int, Row, Row>(
        tableView: tableView,
        identifier: { $0 },
        cellProvider: { [weak self] _, _, row in self?.cell(for: row) }
    )

    init() {
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init() is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "About")
        navigationItem.backButtonDisplayMode = .minimal
        dataSource.update([(0, [.version, .logs, .licenses])])
    }

    private func cell(for row: Row) -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        var content = UIListContentConfiguration.valueCell()
        switch row {
        case .version:
            let info = Bundle.main.infoDictionary
            let version = info?["CFBundleShortVersionString"] as? String ?? "?"
            let build = info?["CFBundleVersion"] as? String ?? "?"
            content.text = String(localized: "Version")
            content.secondaryText = "\(version) (\(build))"
            content.leadingGlyph(.version)
            cell.accessoryType = .none
            cell.selectionStyle = .none
        case .logs:
            content.text = String(localized: "Logs")
            content.leadingGlyph(.logs)
        case .licenses:
            content.text = String(localized: "Open Source Licenses")
            content.leadingGlyph(.licenses)
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath) else { return }
        let page: UIViewController
        switch row {
        case .version:
            return
        case .logs:
            page = LogsController()
        case .licenses:
            page = LicensesViewController()
        }
        navigationController?.pushViewController(page, animated: true)
    }
}
