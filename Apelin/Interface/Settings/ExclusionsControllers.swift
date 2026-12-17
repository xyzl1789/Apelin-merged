import ApelinProtocol
import UIKit

// MARK: - Excluded providers

/// 供应商列表位于页面首行。关闭模式时，勾选表示排除；开启模式时，勾选表示允许使用。
final class ExcludedProvidersController: TableController {
    private enum Row: Equatable {
        case mode
        case provider(AgentProvider)
    }

    private static let modeIdentifier = "__providers_allow_only__"
    private var discoveredProviders: Set<AgentProvider> = []
    private var providerLoader: Task<Void, Never>?

    private lazy var dataSource = TableDataSource<Int, String, Row>(
        tableView: tableView,
        identifier: {
            if case let .provider(provider) = $0 { return provider.rawValue }
            return Self.modeIdentifier
        },
    ) { [weak self] table, _, row in
        guard let self else { return nil }
        let cell = table.dequeueReusableCell(withIdentifier: "provider") ?? UITableViewCell()
        var content = UIListContentConfiguration.cell()
        let toggle = (cell.accessoryView as? UISwitch) ?? UISwitch()
        switch row {
        case .mode:
            content.text = String(localized: "Use Selected Providers")
            toggle.isOn = ModelExclusions.stored.providersAllowOnly
            toggle.accessibilityLabel = String(localized: "Use Selected Providers")
            toggle.accessibilityIdentifier = Self.modeIdentifier
        case let .provider(provider):
            content.text = provider.displayName
            toggle.isOn = ModelExclusions.isProviderSelected(provider)
            toggle.accessibilityLabel = provider.displayName
            toggle.accessibilityIdentifier = provider.rawValue
        }
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        toggle.removeTarget(nil, action: nil, for: .valueChanged)
        toggle.addTarget(self, action: #selector(changed(_:)), for: .valueChanged)
        cell.accessoryView = toggle
        return cell
    }

    private var rows: [Row] {
        var providers = Set(AgentProvider.allCases)
        providers.formUnion(discoveredProviders)
        for raw in ModelExclusions.stored.providers {
            if let provider = AgentProvider(rawValue: raw) { providers.insert(provider) }
        }
        return [.mode] + providers.sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.rawValue < $1.rawValue : order == .orderedAscending
        }.map(Row.provider)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Excluded Providers")
        dataSource.footerTitle = { section in
            guard section == 0 else { return nil }
            return ModelExclusions.stored.providersAllowOnly
                ? String(localized: "Selected Providers Allowlist Footnote")
                : String(localized: "Excluded Providers Footnote")
        }
        updateRows()
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateRows), name: .modelExclusionsChanged, object: nil,
        )
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        providerLoader?.cancel()
        providerLoader = Task { [weak self] in
            guard let accounts = try? await ApelinService.app.agentAccountsWithKnownModels(),
                  !Task.isCancelled, let self
            else { return }
            self.discoveredProviders = Set(accounts.map(\.provider))
            self.updateRows()
        }
    }

    @objc private dynamic func updateRows() {
        dataSource.update([(0, [.mode]), (1, rows)], reconfigure: true)
    }

    @objc private dynamic func changed(_ toggle: UISwitch) {
        guard let raw = toggle.accessibilityIdentifier else { return }
        if raw == Self.modeIdentifier {
            ModelExclusions.setProvidersAllowOnly(toggle.isOn)
            updateRows()
            return
        }
        guard let provider = AgentProvider(rawValue: raw) else { return }
        ModelExclusions.setProvider(provider, selected: toggle.isOn)
    }
}

// MARK: - Excluded models

/// 模型列表使用与供应商列表相同的模式开关。模式关闭时，勾选项被排除；开启时，只有勾选项可用。
/// 页面列出模型选择器中的条目，并保留目录暂时未列出的已选规则，便于查看和修改。
final class ExcludedModelsController: TableController {
    private struct Row: Hashable {
        var provider: String
        var providerName: String
        var model: String
        var isMode = false

        static let mode = Row(provider: "", providerName: "", model: "", isMode: true)
    }

    private static let modeSection = "__models_allow_only_section__"
    private static let modeIdentifier = "__models_allow_only__"

    private lazy var dataSource = TableDataSource<String, Row, Row>(
        tableView: tableView,
        identifier: { $0 },
    ) { [weak self] table, _, row in
        guard let self else { return nil }
        let cell = table.dequeueReusableCell(withIdentifier: "model") ?? UITableViewCell(style: .subtitle, reuseIdentifier: "model")
        var content = UIListContentConfiguration.subtitleCell()
        let toggle = (cell.accessoryView as? UISwitch) ?? UISwitch()
        if row.isMode {
            content.text = String(localized: "Use Selected Models")
            toggle.isOn = ModelExclusions.stored.modelsAllowOnly
            toggle.accessibilityLabel = String(localized: "Use Selected Models")
            toggle.accessibilityIdentifier = Self.modeIdentifier
        } else {
            content.text = row.model
            content.secondaryText = row.providerName
            toggle.isOn = isSelected(row)
            toggle.accessibilityLabel = row.model
            toggle.accessibilityValue = row.providerName
            toggle.accessibilityIdentifier = row.provider + "/" + row.model
        }
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        toggle.removeTarget(nil, action: nil, for: .valueChanged)
        toggle.addTarget(self, action: #selector(changed(_:)), for: .valueChanged)
        cell.accessoryView = toggle
        return cell
    }

    /// Section id → its rows, in the order the providers are shown.
    private var sections: [(String, [Row])] = []
    private var loader: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Excluded Models")
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .add,
            target: self,
            action: #selector(addRule),
        )
        navigationItem.rightBarButtonItem?.accessibilityLabel = String(
            localized: ModelExclusions.stored.modelsAllowOnly ? "Add Allowed Model" : "Add Excluded Model",
        )
        dataSource.headerTitle = { id in
            guard id != Self.modeSection else { return nil }
            return self.sections.first { $0.0 == id }?.1.first?.providerName
        }
        dataSource.footerTitle = { id in
            guard id == Self.modeSection else { return nil }
            return ModelExclusions.stored.modelsAllowOnly
                ? String(localized: "Selected Models Allowlist Footnote")
                : String(localized: "Excluded Models Footnote")
        }
        rebuild()
        load()
        for name in [Notification.Name.enabledModelsChanged, .modelExclusionsChanged] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(updateRows),
                name: name,
                object: nil,
            )
        }
    }

    @objc(apelin_load) private dynamic func load() {
        loader?.cancel()
        loader = Task { [weak self] in
            guard let self else { return }
            let selected = EnabledModels.selectedModelIDs()
            guard let listed = try? await ApelinService.app
                .agentAccountList(extraModels: selected, onlyExtraModels: true).accounts
            else { return }
            guard !Task.isCancelled else { return }
            let accounts = EnabledModels.accounts(from: listed)
            var built: [(String, [Row])] = []
            var index: [String: Int] = [:]
            for account in accounts {
                let provider = account.provider.rawValue
                let rows = (account.models ?? []).map { model in
                    Row(provider: provider, providerName: account.provider.displayName, model: model)
                }
                guard !rows.isEmpty else { continue }
                if let existing = index[provider] {
                    let known = Set(built[existing].1.map(\.model))
                    built[existing].1.append(contentsOf: rows.filter { !known.contains($0.model) })
                } else {
                    index[provider] = built.count
                    built.append((provider, rows))
                }
            }
            self.sections = built
            self.rebuild()
        }
    }

    /// The catalog, plus any excluded model the catalog does not list right
    /// now (a relay that dropped it, or a typed rule): those keep a row, so a
    /// rule is never invisible and always removable.
    private func rebuild() {
        // 同一个 provider 可能有多个账号，它们共用一个 section；模型 id
        // 也可能重复出现。diffable data source 的 section/item identifier
        // 必须唯一，否则 UIKit 会抛出 “identifier already exists” 并闪退。
        var order: [String] = []
        var grouped: [String: [Row]] = [:]
        func append(_ row: Row) {
            if grouped[row.provider] == nil { order.append(row.provider) }
            let existing = grouped[row.provider] ?? []
            guard !existing.contains(where: { $0.model == row.model }) else { return }
            grouped[row.provider, default: []].append(row)
        }
        func append(provider raw: String, models: [String]) {
            guard let provider = AgentProvider(rawValue: raw) else { return }
            for model in models {
                append(Row(provider: raw, providerName: provider.displayName, model: model))
            }
        }
        for (provider, rows) in sections {
            append(provider: provider, models: rows.map(\.model))
        }
        for rule in ModelExclusions.stored.models {
            append(provider: rule.provider, models: [rule.model])
        }
        let shown = order.compactMap { provider -> (String, [Row])? in
            guard let rows = grouped[provider], !rows.isEmpty else { return nil }
            return (provider, rows)
        }.sorted {
            ($0.1.first?.providerName ?? "").localizedStandardCompare($1.1.first?.providerName ?? "") == .orderedAscending
        }
        sections = shown
        dataSource.update([(Self.modeSection, [Row.mode])] + shown, reconfigure: true)
    }

    private func isSelected(_ row: Row) -> Bool {
        guard let provider = AgentProvider(rawValue: row.provider) else { return false }
        return ModelExclusions.isModelSelected(provider, model: row.model)
    }

    @objc private dynamic func updateRows() {
        navigationItem.rightBarButtonItem?.accessibilityLabel = String(
            localized: ModelExclusions.stored.modelsAllowOnly ? "Add Allowed Model" : "Add Excluded Model",
        )
        rebuild()
    }

    @objc private dynamic func changed(_ toggle: UISwitch) {
        guard let id = toggle.accessibilityIdentifier else { return }
        if id == Self.modeIdentifier {
            ModelExclusions.setModelsAllowOnly(toggle.isOn)
            updateRows()
            return
        }
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, let provider = AgentProvider(rawValue: parts[0]) else { return }
        ModelExclusions.setModel(provider, model: parts[1], selected: toggle.isOn)
    }

    @objc private dynamic func addRule() {
        let allowOnly = ModelExclusions.stored.modelsAllowOnly
        presentTextInput(
            title: allowOnly ? "Add Allowed Model" : "Add Excluded Model",
            message: "Type the provider and model id, separated by a slash, for example openAI/gpt-4o.",
            placeholder: "provider/model",
            doneTitle: "Add",
        ) { [weak self] text in
            let parts = text.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2,
                  let provider = AgentProvider(rawValue: parts[0]),
                  !parts[1].isEmpty
            else {
                self?.presentNotice(
                    title: "Invalid Model",
                    message: "Use provider/model, with the provider's exact identifier.",
                )
                return
            }
            ModelExclusions.setModel(provider, model: parts[1], selected: true)
            self?.updateRows()
        }
    }
}
