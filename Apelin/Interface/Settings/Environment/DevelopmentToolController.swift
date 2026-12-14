import ApelinProtocol
import UIKit

/// 返回应用时重新读取，无需重启就能看到包管理器中的变更。
final class DevelopmentToolController: UITableViewController {
    private var rows: [DevelopmentToolRow] = []
    private var task: Task<Void, Never>?
    private var footer = String(localized: "Connecting…")

    init() {
        super.init(style: .insetGrouped)
        title = String(localized: "Third-Party Tools")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "tool")
        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(loadTools), for: .valueChanged)
        refreshControl = refresh
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        NotificationCenter.default.addObserver(self, selector: #selector(loadTools), name: UIApplication.didBecomeActiveNotification, object: nil)
        loadTools()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        NotificationCenter.default.removeObserver(self, name: UIApplication.didBecomeActiveNotification, object: nil)
        task?.cancel()
        refreshControl?.endRefreshing()
    }

    @objc private func loadTools() {
        task?.cancel()
        footer = String(localized: "Connecting…")
        tableView.reloadData()
        task = Task { [weak self] in
            do {
                let result = try await ApelinService.app.developmentTools()
                guard !Task.isCancelled, let self else { return }
                rows = result.tools
                footer = String(localized: "A missing tool is installed from your package manager.")
            } catch {
                guard !Task.isCancelled, let self else { return }
                rows = []
                footer = String(localized: "Unavailable")
            }
            self?.refreshControl?.endRefreshing()
            self?.tableView.reloadData()
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 1 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? { footer }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "tool", for: indexPath)
        let row = rows[indexPath.row]
        var content = cell.defaultContentConfiguration()
        content.text = row.program
        let glyph: SettingsGlyph
        switch row.program {
        case "ldid": glyph = .signingTool
        case "git": glyph = .git
        case "python3": glyph = .python
        default: glyph = .developmentTools
        }
        content.leadingGlyph(glyph, tint: view.tintColor)
        if row.present {
            content.secondaryText = [String(localized: "Installed"), row.version].compactMap { $0 }.joined(separator: " · ")
        } else {
            content.secondaryText = String(localized: "Not Installed")
        }
        cell.contentConfiguration = content
        cell.accessoryType = row.present ? .none : .disclosureIndicator
        cell.selectionStyle = row.present ? .none : .default
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let row = rows[indexPath.row]
        guard !row.present, ["ldid", "git", "python3"].contains(row.packageID) else { return }
        let message = String(format: String(localized: "Install %@ from your package manager."), row.packageID)
        let alert = UIAlertController(title: row.packageID, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Open"), style: .default) { [weak self] _ in
            self?.open(package: row.packageID, trying: ["sileo", "irisin"])
        })
        present(alert, animated: true)
    }

    private func open(package id: String, trying schemes: [String]) {
        guard let scheme = schemes.first, let url = URL(string: "\(scheme)://package/\(id)") else {
            let alert = UIAlertController(title: title, message: String(localized: "No package manager is installed on this device."), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "Close"), style: .default))
            present(alert, animated: true)
            return
        }
        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            guard !opened else { return }
            Task { @MainActor in self?.open(package: id, trying: Array(schemes.dropFirst())) }
        }
    }
}
