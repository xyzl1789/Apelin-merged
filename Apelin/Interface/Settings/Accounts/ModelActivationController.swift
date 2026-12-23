import AlertController
import ApelinCore
import ApelinProtocol
import UIKit

/// Saves one provider's enabled models only when the user confirms.
final class ModelActivationController: TableController, UISearchResultsUpdating {
    private let account: AgentAccount
    @objc private dynamic var selected: Set<String>
    @objc private dynamic var shown: [String]
    @objc private dynamic var models: [String]
    @objc private dynamic var custom: Set<String>
    @objc private dynamic var hidden: Set<String>
    /// The limits each model has when the user sets none, as apelin-agent
    /// read them with the list: what an empty field shows.
    private var automaticLimits: [String: AgentModelLimits] = [:]
    private var imageInputs: [String: Bool] = [:]
    private var listedEfforts: [String: [AgentReasoningEffort]] = [:]
    private var loader: Task<Void, Never>?
    @objc private dynamic var saving = false
    /// 原地显示拉取进度，保留当前模型列表及搜索状态。
    private let fetchSpinner = UIActivityIndicatorView(style: .medium)
    private var fetchItem: UIBarButtonItem?
    private var fetching = false
    private var verification: TaskHandle?
    private let search = UISearchController(searchResultsController: nil)
    private var batchSession: ModelBatchTestSession?
    private weak var headerActionCenterYConstraint: NSLayoutConstraint?

    init(account: AgentAccount) {
        self.account = account
        let available = account.models ?? []
        let enabled = EnabledModels.ids(for: account.provider, storeID: account.storeID)
        custom = Set(EnabledModels.customIDs(for: account.provider, storeID: account.storeID))
        hidden = EnabledModels.hiddenIDs(for: account.provider, storeID: account.storeID)
        selected = enabled.subtracting(hidden)
        models = Self.merged(available, custom: custom, selected: selected, hidden: hidden, sort: account.isAPIKeyAccount)
        shown = models
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(account:)")
    }

    private static func merged(_ listed: [String], custom: Set<String>, selected: Set<String>, hidden: Set<String>, sort: Bool) -> [String] {
        var seen = hidden
        let result = (listed + custom.union(selected).sorted()).filter { seen.insert($0).inserted }
        return sort ? result.sorted() : result
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Enable Models")
        navigationItem.largeTitleDisplayMode = .never
        let menu = usesAPIKey
            ? UIMenu(children: [UIAction(title: String(localized: "Save Without Verification")) { [weak self] _ in
                self?.save(verify: false)
            }])
            : nil
        let save = UIBarButtonItem(
            title: String(localized: "Save"),
            primaryAction: UIAction { [weak self] _ in self?.save() },
            menu: menu,
        )
        let fetch = UIBarButtonItem(
            image: UIImage(systemName: "arrow.clockwise"),
            primaryAction: UIAction { [weak self] _ in self?.fetchModels() },
        )
        fetch.accessibilityLabel = String(localized: "刷新模型", table: "Quota")
        fetchItem = fetch
        fetchSpinner.accessibilityLabel = String(localized: "正在拉取模型", table: "Quota")
        navigationItem.rightBarButtonItems = [save, addModelItem(), fetch]
        search.searchResultsUpdater = self
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = String(localized: "Search Models")
        search.searchBar.autocapitalizationType = .none
        navigationItem.searchController = search
        definesPresentationContext = true
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "model")
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(batchTestChanged),
            name: ModelBatchTestSession.didChange,
            object: nil,
        )
        updateRows()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        loader?.cancel()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isMovingFromParent || isBeingDismissed || navigationController?.isBeingDismissed == true {
            batchSession?.stop()
            batchSession = nil
            NotificationCenter.default.removeObserver(self, name: ModelBatchTestSession.didChange, object: nil)
        }
    }

    @objc private dynamic func batchTestChanged() {
        updateRows()
    }

    private func startBatchTest() {
        guard !fetching, !saving, !models.isEmpty else { return }
        let session: ModelBatchTestSession
        let startsNew: Bool
        if let existing = batchSession, existing.running || existing.models == models {
            session = existing
            startsNew = false
        } else {
            batchSession?.stop()
            session = ModelBatchTestSession(account: account, models: models)
            batchSession = session
            startsNew = true
        }
        let page = ModelBatchTestController(session: session)
        navigationController?.pushViewController(page, animated: true)
        if startsNew {
            session.start()
        }
    }

    override func tableView(
        _: UITableView,
        willDisplayHeaderView view: UIView,
        forSection section: Int,
    ) {
        guard section == 0 else { return }
        configureHeaderAction(in: view)
    }

    private func configureHeaderAction(in view: UIView) {
        let existing = view.viewWithTag(Self.headerActionTag) as? UIButton
        let headerLabel = Self.headerLabel(in: view, excluding: existing)
        let button: UIButton
        if let existing {
            button = existing
        } else {
            button = UIButton(type: .system)
            button.tag = Self.headerActionTag
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.addAction(UIAction { [weak self] _ in self?.startBatchTest() }, for: .touchUpInside)
            button.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(button)
            NSLayoutConstraint.activate([
                button.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            ])
        }
        button.setTitle(String(localized: "Test All Models"), for: .normal)
        button.titleLabel?.font = headerLabel?.font ?? .preferredFont(forTextStyle: .footnote)
        button.titleLabel?.adjustsFontForContentSizeCategory = headerLabel?.adjustsFontForContentSizeCategory ?? true
        button.setTitleColor(headerLabel?.textColor ?? .secondaryLabel, for: .normal)
        button.accessibilityLabel = String(localized: "Test All Models")
        button.isEnabled = !models.isEmpty && !fetching && !saving
        headerActionCenterYConstraint?.isActive = false
        let centerY = headerLabel?.centerYAnchor ?? view.centerYAnchor
        let constraint = button.centerYAnchor.constraint(equalTo: centerY)
        constraint.isActive = true
        headerActionCenterYConstraint = constraint
    }

    private static let headerActionTag = 0x4D4F4445

    private static func headerLabel(in view: UIView, excluding excluded: UIView?) -> UILabel? {
        if let excluded, view === excluded { return nil }
        if let label = view as? UILabel { return label }
        for subview in view.subviews {
            if let found = headerLabel(in: subview, excluding: excluded) {
                return found
            }
        }
        return nil
    }

    private struct ModelRow: Equatable {
        let id: String
        let selected: Bool
        let detail: String?
        let testState: ModelBatchTestState?
    }

    private lazy var dataSource = TableDataSource<Int, String, ModelRow>(
        tableView: tableView,
        identifier: { $0.id },
    ) { [weak self] table, indexPath, row in
        self?.cell(in: table, at: indexPath, row: row)
    }

    @objc private dynamic func updateRows() {
        dataSource.headerTitle = { [weak self] _ in self.map { AccountNames.groupTitle(for: $0.account) } }
        dataSource.footerTitle = { _ in String(localized: "Choose the models to show in the chat model picker. You can change this later in Model Providers.") }
        dataSource.allowsEditing = true
        let rows = shown.map { model in
            ModelRow(
                id: model,
                selected: selected.contains(model),
                detail: settingsSummary(for: model),
                testState: batchSession?.statuses[model],
            )
        }
        dataSource.update([(0, rows)], reconfigure: true)
        if let header = tableView.headerView(forSection: 0) {
            configureHeaderAction(in: header)
        }
    }

    private func settingsSummary(for model: String) -> String? {
        let values = ModelParameters.values(for: account.provider, storeID: account.storeID, model: model)
        let limits = ModelLimitsStore.limits(for: account.provider, storeID: account.storeID, model: model)
        switch (limits != nil, values.reasoning, values.acceptsImages) {
        case (false, nil, nil): return nil
        case (true, nil, nil): return String(localized: "Custom token limits")
        case (false, true, nil): return String(localized: "Thinking levels on")
        case (false, false, nil): return String(localized: "Thinking levels off")
        case (false, nil, true): return String(localized: "Image input on")
        case (false, nil, false): return String(localized: "Image input off")
        default: return String(localized: "Custom model settings")
        }
    }

    @objc private dynamic var usesAPIKey: Bool {
        account.isAPIKeyAccount
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard loader == nil else { return }
        fetchModels()
    }

    private func addModelItem() -> UIBarButtonItem {
        let item = UIBarButtonItem(
            image: UIImage(systemName: "plus"),
            primaryAction: UIAction { [weak self] _ in self?.addCustomModel() },
        )
        item.accessibilityLabel = String(localized: "Add Custom Model")
        return item
    }

    /// 刷新图标原位变成转圈，保存与自定义模型按钮不移位。
    private func showFetching(_ active: Bool) {
        guard let fetchItem, var items = navigationItem.rightBarButtonItems else { return }
        if active {
            fetchSpinner.startAnimating()
            let item = UIBarButtonItem(customView: fetchSpinner)
            items = items.map { $0 === fetchItem ? item : $0 }
        } else {
            fetchSpinner.stopAnimating()
            items = items.map { $0.customView === fetchSpinner ? fetchItem : $0 }
        }
        navigationItem.rightBarButtonItems = items
    }

    @objc private dynamic func fetchModels() {
        guard !fetching, !saving else { return }
        fetching = true
        updateRows()
        dataSource.beginLoad()
        navigationItem.prompt = nil
        showFetching(true)
        loader = Task { [weak self] in
            guard let self else { return }
            defer {
                fetching = false
                showFetching(false)
                updateRows()
            }
            do {
                let fetched = try await ApelinService.app.agentModelList(
                    provider: account.provider,
                    accountID: account.storeID,
                    limitsFor: custom.union(selected).sorted(),
                )
                guard !Task.isCancelled else { return }
                automaticLimits = fetched.limits ?? automaticLimits
                imageInputs = fetched.imageInputs ?? imageInputs
                if let levels = fetched.reasoningEfforts {
                    listedEfforts = levels
                    if !usesAPIKey {
                        NotificationCenter.default.post(name: .modelListingChanged, object: account.provider,
                                                        userInfo: ["storeID": account.storeID ?? "", "levels": levels])
                    }
                }
                if !fetched.models.isEmpty {
                    models = Self.merged(fetched.models, custom: custom, selected: selected, hidden: hidden, sort: usesAPIKey)
                } else {
                    navigationItem.prompt = String(localized: "无法拉取模型", table: "Quota")
                }
                updateSearchResults(for: search)
            } catch {
                guard !Task.isCancelled else { return }
                let message = error.localizedDescription
                let status = message.range(of: #"HTTP \d{3}"#, options: .regularExpression)
                navigationItem.prompt = "无法拉取模型" + (status.map { " · " + String(message[$0]) } ?? "")
                updateSearchResults(for: search)
            }
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        // 徽章图标按当前外观着色后是原样图，深浅色切换要重排单元格换新图。
        if previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            updateRows()
        }
    }

    @objc dynamic func updateSearchResults(for searchController: UISearchController) {
        let query = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { shown = models; updateRows(); return }
        // Ranked, not just filtered: an exact name or a word that starts with
        // the query comes before a model whose id happens to contain it. The
        // catalog's name and the wire id are both searched, and the cell shows
        // whichever answered.
        shown = SearchScorer.sorted(models, query: query) { [weak self] model in
            guard let self else { return model }
            if let title = self.account.catalogTitle(for: model) {
                return "\(title) \(model)"
            }
            return model
        }
        updateRows()
    }

    private func cell(in tableView: UITableView, at indexPath: IndexPath, row: ModelRow) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "model", for: indexPath)
        let model = row.id
        var content = cell.defaultContentConfiguration()
        // The catalog's name over the provider's id: the id is what the
        // conversation sends, and it stays readable under the name.
        let title = account.displayName(for: model)
        content.textProperties.numberOfLines = 0
        if account.catalogTitle(for: model) != nil {
            content.secondaryText = model
            content.secondaryTextProperties.color = .secondaryLabel
        }
        // 照 Minis：能力直接以图标显示在模型名后（SF Symbols 的
        // text.bubble / eye / video / doc.text / mic.fill / brain），不做
        // 文字后缀——图标一行看全，占位也小。
        let badges = account.abilityBadges(for: model)
        let result = NSMutableAttributedString()
        if let state = row.testState {
            result.append(Self.testDot(for: state))
        }
        result.append(NSAttributedString(string: title))
        if !badges.isEmpty {
            result.append(NSAttributedString(string: "  "))
            for badge in badges {
                let config = UIImage.SymbolConfiguration(pointSize: 11, weight: .medium)
                guard let image = UIImage(systemName: badge.symbolName, withConfiguration: config) else { continue }
                // NSTextAttachment 里的模板图不会随深浅色切换重新着色，深色下
                // 留着浅色的描边就看不清了。按当前外观着成 label 色的原样图，
                // 外观变化时 traitCollectionDidChange 重排单元格换新图。
                let tinted = image.withTintColor(.label, renderingMode: .alwaysOriginal)
                let attachment = NSTextAttachment()
                attachment.image = tinted
                attachment.bounds = CGRect(x: 0, y: -2, width: image.size.width, height: image.size.height)
                result.append(NSAttributedString(attachment: attachment))
                result.append(NSAttributedString(string: " "))
            }
        }
        content.text = nil
        content.attributedText = result
        cell.contentConfiguration = content
        cell.accessoryType = row.selected ? .checkmark : .none
        cell.accessibilityTraits = row.selected ? [.button, .selected] : [.button]
        cell.accessibilityValue = row.testState.map(Self.testStateLabel)
        // As Wi-Fi's list: the check leads, drawn clear on a row not
        // picked so every name starts at one edge, and the trailing button
        // opens the model's limits (#68).
        content.image = UIImage(systemName: "checkmark", withConfiguration: UIImage.SymbolConfiguration(weight: .semibold))
        content.imageProperties.tintColor = row.selected ? .tintColor : .clear
        content.secondaryText = row.detail
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        cell.accessoryType = .none
        let limits = UIButton(type: .detailDisclosure, primaryAction: UIAction { [weak self] _ in
            self?.showLimits(of: model)
        })
        limits.accessibilityLabel = String(localized: "Model Settings")
        cell.accessoryView = limits
        cell.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: String(localized: "Model Settings")) { [weak self] _ in
                self?.showLimits(of: model)
                return true
            },
        ]
        return cell
    }

    private static func testStateLabel(_ state: ModelBatchTestState) -> String {
        switch state {
        case .passed: return String(localized: "Passed")
        case .failed: return String(localized: "Failed")
        case .waiting, .testing, .cancelled: return String(localized: "Testing…")
        }
    }

    private static func testDot(for state: ModelBatchTestState) -> NSAttributedString {
        let color: UIColor
        switch state {
        case .passed: color = .systemGreen
        case .failed: color = .systemRed
        case .waiting, .testing, .cancelled: color = .systemYellow
        }
        let dot = NSAttributedString(
            string: "● ",
            attributes: [
                .foregroundColor: color,
                .font: UIFont.systemFont(ofSize: 8, weight: .semibold),
                .baselineOffset: 1.5,
            ],
        )
        return dot
    }

    /// The page that sets `model`'s context window, largest reply and thinking levels.
    @objc private dynamic func showLimits(of model: String) {
        guard !saving else { return }
        let reported = listedEfforts[model] ?? account.reasoningEfforts?[model] ?? []
        let explicit = ModelParameters.values(for: account.provider, storeID: account.storeID, model: model).reasoningEfforts
        let catalogSupportsReasoning = explicit?.contains { $0 != .off } ?? !ComposerModelSelection.catalogEfforts(reported).isEmpty
        let page = ModelLimitsController(
            provider: account.provider,
            storeID: account.storeID,
            model: model,
            automatic: automaticLimits[model],
            catalogSupportsReasoning: catalogSupportsReasoning,
            automaticImages: imageInputs[model] ?? account.capabilities?[model]?.acceptsImages,
        )
        page.onSave = { [weak self] in self?.updateRows() }
        navigationController?.pushViewController(page, animated: true)
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !saving, let model = dataSource.itemIdentifier(for: indexPath) else { return }
        if !selected.insert(model).inserted {
            selected.remove(model)
        }
        updateRows()
    }

    override func tableView(
        _: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath,
    ) -> UISwipeActionsConfiguration? {
        guard !saving, let model = dataSource.itemIdentifier(for: indexPath) else { return nil }
        let delete = UIContextualAction(
            style: .destructive,
            title: String(localized: "Delete"),
        ) { [weak self] _, _, completion in
            guard let self, !saving, let row = shown.firstIndex(of: model) else { completion(false); return }
            selected.remove(model)
            custom.remove(model)
            hidden.insert(model)
            models.removeAll { $0 == model }
            shown.remove(at: row)
            completion(true)
            updateRows()
        }
        delete.image = UIImage(systemName: "trash")
        return UISwipeActionsConfiguration(actions: [delete])
    }

    @objc private dynamic func addCustomModel() {
        let alert = AlertInputViewController(
            title: "Add Custom Model",
            message: "Enter the model ID accepted by this provider.",
            placeholder: "Model ID",
            text: "",
            doneButtonText: "Add",
        ) { [weak self] value in
            guard let self else { return }
            let id = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id.count <= 256, !id.contains(where: \.isWhitespace) else {
                presentNotice(
                    title: "Invalid Model ID",
                    message: String(localized: "Enter a model ID without spaces or line breaks."),
                )
                return
            }
            custom.insert(id)
            hidden.remove(id)
            models = Self.merged(models, custom: custom, selected: selected, hidden: hidden, sort: usesAPIKey)
            selected.insert(id)
            updateSearchResults(for: search)
        }
        present(alert, animated: true)
    }

    @objc private dynamic func save(verify: Bool = true) {
        guard !saving else { return }
        guard usesAPIKey && verify || account.provider == .githubCopilot,
              !selected.isEmpty
        else { finishSaving(); return }
        saving = true
        updateRows()
        navigationController?.isModalInPresentation = true
        navigationItem.leftBarButtonItem?.isEnabled = false
        navigationItem.rightBarButtonItems?.forEach { $0.isEnabled = false }
        Task { [weak self] in
            guard let self else { return }
            defer {
                saving = false
                verification = nil
                updateRows()
                navigationController?.isModalInPresentation = false
                navigationItem.leftBarButtonItem?.isEnabled = true
                navigationItem.rightBarButtonItems?.forEach { $0.isEnabled = true }
            }
            do {
                try await ProviderProgress.run(
                    title: usesAPIKey ? "Verifying Models" : "Enabling Models",
                    message: "Waiting for a response from each selected model…",
                    from: self,
                    cancel: { [weak self] in
                        if let handle = self?.verification {
                            try? await ApelinService.app.agentSignInCancel(taskID: handle.taskID)
                        }
                    },
                ) {
                    let handle = try await ApelinService.app.agentModelActivate(
                        provider: self.account.provider,
                        accountID: self.account.storeID,
                        models: self.selected.sorted(),
                    )
                    self.verification = handle
                    if Task.isCancelled {
                        try? await ApelinService.app.agentSignInCancel(taskID: handle.taskID)
                        throw CancellationError()
                    }
                    for try await event in ApelinService.app.events(of: handle) {
                        guard event.kind == TaskEvent.stateKind,
                              let state = event.payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:)),
                              state.isTerminal
                        else { continue }
                        if state == .cancelled {
                            throw CancellationError()
                        }
                        guard state == .succeeded else {
                            throw ApelinError(
                                .unavailable,
                                event.payload?["message"]?.stringValue
                                    ?? String(localized: "Model verification failed."),
                            )
                        }
                        return
                    }
                    throw ApelinError(.unavailable, String(localized: "Model verification did not finish."))
                }
                finishSaving()
            } catch {
                if !(error is CancellationError) {
                    presentNotice(title: "Unable to Verify Models", message: error.readableMessage)
                }
            }
        }
    }

    @objc private dynamic func finishSaving() {
        EnabledModels.save(selected, custom: custom, hidden: hidden, for: account.provider, storeID: account.storeID)
        dismiss(animated: true)
    }
}
