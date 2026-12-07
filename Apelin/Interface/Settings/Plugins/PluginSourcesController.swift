import UIKit

@MainActor
final class PluginSourcesController: TableController {
    private var sources: [PluginCatalogSource] = []
    private let onChanged: () -> Void
    private var busy = false
    private var current = false
    private var operation: Task<Void, Never>?

    init(onChanged: @escaping () -> Void = {}) {
        self.onChanged = onChanged
        super.init(style: .insetGrouped)
    }
    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }
    deinit { operation?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        APPluginNativeSetProtectedRoot(view, true)
        title = String(localized: "Plugin Sources")
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "plus"), primaryAction: UIAction { [weak self] _ in self?.addSource() })
        navigationItem.rightBarButtonItem?.accessibilityLabel = String(localized: "Add Source")
        load(changed: false) { try await PluginStoreService.sources() }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true { operation?.cancel() }
    }
    private func load(changed: Bool, completion: ((Bool) -> Void)? = nil, _ action: @escaping @Sendable () async throws -> PluginSourceListing) {
        guard !busy else { completion?(false); return }
        busy = true
        current = false
        navigationItem.rightBarButtonItem?.isEnabled = false
        operation = Task { [weak self] in
            defer {
                self?.busy = false
                self?.operation = nil
                self?.tableView.reloadData()
                self?.navigationItem.rightBarButtonItem?.isEnabled = true
            }
            do {
                let result = try await action()
                try Task.checkCancellation()
                guard let self else { completion?(false); return }
                sources = result.sources
                current = true
                completion?(true)
                if changed { onChanged() }
                if !result.warnings.isEmpty { presentNotice(title: "Invalid Source", message: result.warnings.joined(separator: "\n")) }
            } catch is CancellationError { completion?(false) }
            catch {
                completion?(false)
                self?.presentNotice(title: "Invalid Source", message: error.localizedDescription)
            }
        }
    }
    private func addSource() {
        guard !busy, current else { return }
        let alert = UIAlertController(title: String(localized: "Add Plugin Source"), message: String(localized: "Enter a plugin catalog index.json URL."), preferredStyle: .alert)
        alert.addTextField { $0.placeholder = String(localized: "Source Name") }
        alert.addTextField {
            $0.placeholder = "https://raw.githubusercontent.com/user/repo/main/index.json"
            $0.keyboardType = .URL
            $0.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Add"), style: .default) { [weak self, weak alert] _ in
            guard let name = alert?.textFields?[0].text,
                  let url = alert?.textFields?[1].text?.trimmingCharacters(in: .whitespacesAndNewlines), !url.isEmpty else { return }
            self?.load(changed: true) { try await PluginStoreService.addSource(name: name, url: url) }
        })
        alert.loadViewIfNeeded()
        APPluginNativeSetProtectedRoot(alert.view, true)
        present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { sources.count }
    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let source = sources[indexPath.row]
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = source.name
        content.secondaryText = source.url
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.numberOfLines = 2
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        return cell
    }
    override func tableView(_: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard current, !busy, sources.indices.contains(indexPath.row) else { return nil }
        let source = sources[indexPath.row]
        guard !source.isDefault else { return nil }
        let action = UIContextualAction(style: .destructive, title: String(localized: "Delete")) { [weak self] _, _, done in
            guard let self else { done(false); return }
            load(changed: true, completion: done) { try await PluginStoreService.removeSource(source) }
        }
        return UISwipeActionsConfiguration(actions: [action])
    }
}
