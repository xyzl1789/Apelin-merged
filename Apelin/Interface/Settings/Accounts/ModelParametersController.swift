import ApelinProtocol
import UIKit

/// One provider's models, each with the figures the app reads it against:
/// what its catalog entry, or its own record, says unless the user set
/// something here.
final class ModelParametersController: TableController {
    private let account: AgentAccount
    private var models: [String]
    private var capabilities: [String: AgentModelCapabilities]
    private var efforts: [String: [AgentReasoningEffort]]
    private var tiers: [String: [AgentServiceTier]]
    private var capabilitiesTask: Task<Void, Never>?
    private weak var openForm: ModelParameterFormController?

    init(account: AgentAccount) {
        self.account = account
        capabilities = account.capabilities ?? [:]
        efforts = account.reasoningEfforts ?? [:]
        tiers = account.serviceTiers ?? [:]
        let enabled = EnabledModels.ids(for: account.provider, storeID: account.storeID)
        let known = account.models ?? []
        models = Set(known)
            .union(enabled)
            .union(EnabledModels.customIDs(for: account.provider, storeID: account.storeID))
            .subtracting(EnabledModels.hiddenIDs(for: account.provider, storeID: account.storeID))
            .sorted()
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(account:)")
    }

    deinit {
        capabilitiesTask?.cancel()
    }

    private func loadCapabilities() {
        guard !models.isEmpty else { return }
        let provider = account.provider
        let storeID = account.storeID
        let requested = models
        capabilitiesTask = Task { [weak self] in
            let response = try? await ApelinService.app.agentAccountList(
                extraModels: [AccountPreferences.storageKey(provider: provider, storeID: storeID): requested],
                onlyExtraModels: true,
            )
            guard !Task.isCancelled, let self,
                  let updated = response?.accounts.first(where: { AccountPreferences.matching($0, provider: provider, storeID: storeID) })
            else { return }
            let found = updated.capabilities ?? [:]
            capabilities.merge(found) { _, newer in newer }
            efforts.merge(updated.reasoningEfforts ?? [:]) { _, newer in newer }
            tiers.merge(updated.serviceTiers ?? [:]) { _, newer in newer }
            dataSource.update([(0, models)], changedItems: Set(found.keys))
            if let openForm {
                let id = openForm.model
                openForm.updateCatalog(capabilities[id], efforts: efforts[id] ?? [], tiers: tiers[id] ?? [])
            }
        }
    }

    private lazy var dataSource = TableDataSource<Int, String, String>(
        tableView: tableView,
        identifier: { $0 },
    ) { [weak self] _, _, model in
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        var content = cell.defaultContentConfiguration()
        // The catalog's name where one knows the model; its id under it stays
        // one tap away, on the model's own page.
        let catalog = self?.capabilities[model]
        content.text = catalog?.displayName(for: model) ?? self?.account.displayName(for: model) ?? model
        content.textProperties.numberOfLines = 0
        let values = self.map { ModelParameters.values(for: $0.account.provider, storeID: $0.account.storeID, model: model) }
        // The figure a conversation is read against: the user's when set, and
        // the catalog entry's otherwise.
        let window = values?.contextWindow ?? catalog?.contextWindow
        content.secondaryText = window.map { String(localized: "\($0.formatted()) tokens") }
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        cell.accessibilityValue = window.map { String(localized: "\($0.formatted()) tokens") }
        return cell
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Model Parameters")
        navigationItem.largeTitleDisplayMode = .never
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        dataSource.headerTitle = { [weak self] _ in
            self.map { AccountNames.groupTitle(for: $0.account) }
        }
        dataSource.footerTitle = { _ in
            String(localized: "A figure set here is the one your conversations read this model against, in place of what the catalog and the provider report.")
        }
        dataSource.update([(0, models)])
        loadCapabilities()
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let model = dataSource.itemIdentifier(for: indexPath) else { return }
        let form = ModelParameterFormController(
            model: model,
            provider: account.provider,
            storeID: account.storeID,
            catalog: capabilities[model],
            catalogEfforts: efforts[model] ?? [],
            catalogTiers: tiers[model] ?? [],
            isAzureEndpoint: account.isAzureEndpoint == true,
            onSave: { [weak self] in self?.dataSource.update([(0, self?.models ?? [])], changedItems: [model]) },
        )
        openForm = form
        navigationController?.pushViewController(form, animated: true)
    }
}

/// One model's figures: the window a conversation is measured against, the
/// most a reply may be, and what the model itself takes — the catalog's answer
/// for it shown first, and the user's where they set one.
final class ModelParameterFormController: TableController {
    fileprivate let model: String
    private let provider: AgentProvider
    private let storeID: String?
    /// What the catalogs read this model as, when either named it.
    private var catalog: AgentModelCapabilities?
    private let onSave: () -> Void
    private var values: ModelParameters.Values
    private var window = UITextField()
    private var output = UITextField()
    private var follow = UISwitch()
    private var images = UISwitch()
    private var reasoning = UISwitch()

    private let isAzureEndpoint: Bool
    private var catalogEfforts: [AgentReasoningEffort]
    private var catalogTiers: [AgentServiceTier]
    private enum Section: Hashable { case catalog, window, output, model, routing }
    private enum Row: Hashable { case entry, follow, window, output, images, reasoning, efforts, wireProtocol, serviceTiers }

    init(
        model: String,
        provider: AgentProvider,
        storeID: String? = nil,
        catalog: AgentModelCapabilities?,
        catalogEfforts: [AgentReasoningEffort] = [],
        catalogTiers: [AgentServiceTier] = [],
        isAzureEndpoint: Bool = false,
        onSave: @escaping () -> Void,
    ) {
        self.isAzureEndpoint = isAzureEndpoint
        self.model = model
        self.provider = provider
        self.storeID = storeID
        self.catalog = catalog
        self.catalogEfforts = catalogEfforts
        self.catalogTiers = catalogTiers
        self.onSave = onSave
        values = ModelParameters.values(for: provider, storeID: storeID, model: model)
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(model:provider:catalog:onSave:)")
    }

    /// The entry the catalogs found, in their own words: the copy it was read
    /// from, the provider key and the name it spells, and the figures a
    /// conversation is read against — so the window is on the row that names
    /// the entry, not only in a field left empty.
    private var catalogLine: String {
        guard let catalog else { return String(localized: "Not in Any Catalog") }
        let name = catalog.catalogName ?? model
        let copy: String
        switch catalog.source {
        case "live": copy = "供应商实时数据"
        case "family": copy = "继承自同系列模型"
        case "models.dev": copy = "models.dev"
        default: copy = "内置目录"
        }
        var line = catalog.catalogProvider.flatMap { $0.isEmpty ? nil : "\(copy) · \($0)/\(name)" }
            ?? "\(copy) · \(name)"
        var figures: [String] = []
        if let window = catalog.contextWindow {
            figures.append(String(localized: "\(window.formatted()) tokens"))
        }
        if let tokens = catalog.maxTokens {
            figures.append(String(localized: "\(tokens.formatted()) tokens"))
        }
        if !figures.isEmpty {
            line += " · " + figures.joined(separator: " / ")
        }
        return line
    }

    private lazy var dataSource = TableDataSource<Section, Row, Row>(
        tableView: tableView,
        identifier: { $0 },
    ) { [weak self] _, _, row in
        guard let self else { return nil }
        switch row {
        case .entry:
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            var content = cell.defaultContentConfiguration()
            content.text = String(localized: "Catalog Entry")
            content.secondaryText = catalogLine
            content.leadingGlyph(.catalogEntry)
            content.secondaryTextProperties.color = catalog == nil ? .secondaryLabel : .label
            content.secondaryTextProperties.numberOfLines = 0
            cell.contentConfiguration = content
            cell.selectionStyle = .none
            cell.accessibilityValue = catalogLine
            return cell
        case .follow:
            return switchCell(follow, titled: String(localized: "Apply Catalog Figures"))
        case .images:
            return switchCell(images, titled: String(localized: "Image Input"))
        case .reasoning:
            return switchCell(reasoning, titled: String(localized: "Reasons Before Answering"))
        case .efforts, .wireProtocol, .serviceTiers:
            let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
            var content = cell.defaultContentConfiguration()
            let item = routingItem(row)
            content.text = item.title
            content.secondaryText = item.detail
            content.secondaryTextProperties.numberOfLines = 0
            content.leadingGlyph(.parameter)
            cell.contentConfiguration = content
            cell.accessoryType = .disclosureIndicator
            return cell
        case .window, .output:
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            var content = cell.defaultContentConfiguration()
            content.text = row == .window
                ? String(localized: "Context Window")
                : String(localized: "Max Output Tokens")
            content.leadingGlyph(.parameter)
            cell.contentConfiguration = content
            let field = row == .window ? window : output
            field.accessibilityLabel = content.text
            field.frame = CGRect(x: 0, y: 0, width: 120, height: 30)
            cell.accessoryView = field
            return cell
        }
    }

    /// A row that names its switch: the switch speaks its own on and off, and
    /// the row's name is what tells it apart from the others.
    private func switchCell(_ toggle: UISwitch, titled title: String) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        var content = cell.defaultContentConfiguration()
        content.text = title
        content.textProperties.numberOfLines = 0
        content.leadingGlyph(.parameter)
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        toggle.accessibilityLabel = title
        cell.accessoryView = toggle
        return cell
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // The catalog's name, with the provider's own id above it — the id is
        // what the conversation sends and what a provider's list calls it.
        let name = catalog?.displayName(for: model)
        title = name ?? model
        if name != nil {
            navigationItem.prompt = model
        }
        navigationItem.largeTitleDisplayMode = .never
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        for field in [window, output] {
            let size = UIFont.preferredFont(forTextStyle: .body).pointSize
            field.font = .monospacedDigitSystemFont(ofSize: size, weight: .regular)
            field.adjustsFontForContentSizeCategory = true
            field.keyboardType = .numberPad
            field.textAlignment = .right
            field.placeholder = String(localized: "Model's Own")
            field.accessibilityValue = field.placeholder
        }
        window.text = values.contextWindow.map { "\($0)" }
        output.text = values.maxTokens.map { "\($0)" }
        // A switch starts where the model is read now: the user's answer when
        // they set one, and the catalog's otherwise. Only a switch they move
        // is saved as theirs.
        follow.isOn = values.followsCatalog ?? true
        follow.addAction(UIAction { [weak self] _ in
            self?.values.followsCatalog = self?.follow.isOn
        }, for: .valueChanged)
        images.isOn = values.acceptsImages ?? catalog?.acceptsImages ?? true
        images.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            values.acceptsImages = images.isOn == catalog?.acceptsImages ? nil : images.isOn
        }, for: .valueChanged)
        reasoning.isOn = effectiveReasoning
        reasoning.addAction(UIAction { [weak self] _ in
            self?.values.reasoning = self?.reasoning.isOn
        }, for: .valueChanged)
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: String(localized: "Save"),
            primaryAction: UIAction { [weak self] _ in self?.save() },
        )
        dataSource.footerTitle = { [weak self] section in
            guard let self else { return nil }
            switch section {
            case .catalog:
                return catalog == nil
                    ? String(localized: "Neither the catalog Apelin ships nor its models.dev copy names this model, so what your provider reports is used.")
                    : String(localized: "Apelin looks a model up by the full name your provider is asked for, and reads it by what the catalog says. Turn this off for an endpoint that refuses a figure it does not honour.")
            case .window:
                return String(localized: "Tokens a conversation may take before your agent compacts it. Leave it empty to use the catalog's figure, or the model's own.")
            case .output:
                return String(localized: "The most a reply may be. Leave it empty to use the catalog's figure, or the model's own.")
            case .routing:
                if provider.kind == .openAICompatible {
                    return "默认跟随账号的接口格式。单独选择协议只影响当前模型。改回「跟随账号」并保存即可恢复。Azure 仅支持两种 OpenAI 格式。"
                }
                return "自动使用供应商和目录报告的档位。只有在新模型缺少选项时才需要手动设置。"
            case .model:
                return String(localized: "A switch here overrides the catalog. A model read as text only is sent no images: theirs are dropped before the message goes.")
            }
        }
        refreshRows()
    }

    private var routingRows: [Row] {
        var rows: [Row] = [.efforts]
        if provider == .githubCopilot || provider.kind == .openAICompatible { rows.append(.wireProtocol) }
        if provider == .openAICodex { rows.append(.serviceTiers) }
        return rows
    }

    private var protocols: [ModelRoutingPicker.Option] {
        var options: [ModelRoutingPicker.Option] = [
            .init(id: AgentAPIFormat.chatCompletions.rawValue, title: "OpenAI Chat Completions"),
            .init(id: AgentAPIFormat.responses.rawValue, title: "OpenAI Responses"),
        ]
        if !isAzureEndpoint { options.append(.init(id: "anthropic-messages", title: "Anthropic Messages")) }
        return options
    }

    private var defaultProtocol: String {
        if provider.kind == .openAICompatible { return "跟随账号" }
        if let name = protocols.first(where: { $0.id == catalog?.wireAPI })?.title { return "自动（\(name)）" }
        return "自动"
    }

    private func routingItem(_ row: Row) -> (title: String, detail: String) {
        switch row {
        case .efforts:
            let labels = (values.reasoningEfforts ?? catalogEfforts).map { ComposerModelBar.title(for: $0) }.joined(separator: "、")
            return ("推理档位", values.reasoningEfforts != nil ? labels : (labels.isEmpty ? "自动" : "自动（\(labels)）"))
        case .serviceTiers:
            let labels = (values.serviceTiers ?? catalogTiers).map { ComposerModelBar.title(for: $0) }.joined(separator: "、")
            if values.serviceTiers?.isEmpty == true { return ("服务档位", "仅标准档位") }
            return ("服务档位", values.serviceTiers != nil ? labels : (labels.isEmpty ? "自动" : "自动（\(labels)）"))
        case .wireProtocol:
            return ("接口协议", protocols.first(where: { $0.id == values.wireAPI })?.title ?? defaultProtocol)
        default: preconditionFailure("无效的模型选项")
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.itemIdentifier(for: indexPath), routingRows.contains(row) else { return }
        let title = routingItem(row).title
        let picker: ModelRoutingPicker
        switch row {
        case .efforts:
            picker = ModelRoutingPicker(
                title: title,
                options: AgentReasoningEffort.allCases.map { .init(id: $0.rawValue, title: ComposerModelBar.title(for: $0)) },
                selected: values.reasoningEfforts?.map(\.rawValue),
            ) { [weak self] picked in
                guard let self else { return }
                values.reasoningEfforts = picked?.compactMap(AgentReasoningEffort.init(rawValue:))
                reasoning.isOn = effectiveReasoning
                refreshRows(changedItems: [row])
            }
        case .serviceTiers:
            picker = ModelRoutingPicker(
                title: title,
                options: AgentServiceTier.allCases.map { .init(id: $0.rawValue, title: ComposerModelBar.title(for: $0)) },
                selected: values.serviceTiers?.map(\.rawValue), allowEmpty: true,
            ) { [weak self] picked in
                self?.values.serviceTiers = picked?.compactMap(AgentServiceTier.init(rawValue:))
                self?.refreshRows(changedItems: [row])
            }
        case .wireProtocol:
            picker = ModelRoutingPicker(
                title: title, options: protocols, selected: values.wireAPI.map { [$0] },
                automatic: defaultProtocol, multiple: false,
            ) { [weak self] picked in
                self?.values.wireAPI = picked?.first
                self?.refreshRows(changedItems: [row])
            }
        default: return
        }
        navigationController?.pushViewController(picker, animated: true)
    }

    private var effectiveReasoning: Bool {
        if let explicit = values.reasoning { return explicit }
        if let efforts = values.reasoningEfforts { return efforts.contains { $0 != .off } }
        return catalog?.reasoning ?? false
    }

    fileprivate func updateCatalog(_ catalog: AgentModelCapabilities?, efforts: [AgentReasoningEffort], tiers: [AgentServiceTier]) {
        self.catalog = catalog
        catalogEfforts = efforts
        catalogTiers = tiers
        guard isViewLoaded else { return }
        let name = catalog?.displayName(for: model)
        title = name ?? model
        navigationItem.prompt = name == nil ? nil : model
        images.isOn = values.acceptsImages ?? catalog?.acceptsImages ?? true
        reasoning.isOn = effectiveReasoning
        refreshRows(changedItems: Set(routingRows + [.entry]))
    }

    private func refreshRows(changedItems: Set<Row> = []) {
        dataSource.update([
            (.catalog, [.entry, .follow]),
            (.window, [.window]),
            (.output, [.output]),
            (.model, provider == .trae || provider == .traeIntl ? [.reasoning] : [.images, .reasoning]),
            (.routing, routingRows),
        ], changedItems: changedItems)
    }

    private func save() {
        guard let contextWindow = figure(window.text), let maxTokens = figure(output.text) else {
            presentNotice(
                title: "Invalid Value",
                message: "Enter a whole number of tokens, or leave the field empty.",
            )
            return
        }
        values.contextWindow = contextWindow
        values.maxTokens = maxTokens
        ModelParameters.save(values, for: provider, storeID: storeID, model: model)
        onSave()
        navigationController?.popViewController(animated: true)
    }

    /// A field's figure: nil for an empty one, and `Int.min` for text that is
    /// not a whole positive number, which `save` refuses.
    private func figure(_ text: String?) -> Int?? {
        let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .some(nil) }
        guard let value = Int(trimmed), value > 0 else { return nil }
        return .some(value)
    }
}
