import ApelinProtocol
import UIKit

private extension WorkflowModel {
    var groupAccountKey: String { AccountPreferences.storageKey(provider: provider, storeID: accountID) }

    var groupAccountTitle: String {
        if let name = AccountNames.customName(for: provider, storeID: accountID) { return name }
        if let number = accountID.flatMap(AgentAccountID.number(of:)) { return "\(provider.displayName) #\(number)" }
        return provider.displayName
    }
}

extension AgentModelGroup {
    var strategyTitle: String {
        strategy == .fallback ? String(localized: "Fallback") : String(localized: "Round Robin")
    }

    var summaryText: String {
        ([strategyTitle] + members.map { $0.groupAccountTitle + " / " + $0.model }).joined(separator: " → ")
    }
}

final class ModelGroupsController: TableController {
    private enum Section { case current, name, strategy, policy, members }
    private let lastKey = "settings.lastEditedModelGroup"
    private var groups = ModelGroupStore.groups
    private var group = AgentModelGroup(name: String(localized: "Default Model Group"), members: [])
    private let nameField = UITextField()
    private var labels: [String: String] = [:]
    private var loader: Task<Void, Never>?
    private var sections: [Section] {
        let base: [Section] = [.name, .strategy, .policy, .members]
        return groups.count > 1 || (!groups.isEmpty && group.members.isEmpty) ? [.current] + base : base
    }

    init() { super.init(style: .insetGrouped) }
    deinit { loader?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Model Groups")
        tableView.keyboardDismissMode = .onDrag
        tableView.allowsSelectionDuringEditing = true
        nameField.placeholder = String(localized: "Group Name")
        nameField.accessibilityLabel = nameField.placeholder
        nameField.font = .preferredFont(forTextStyle: .body)
        nameField.adjustsFontForContentSizeCategory = true
        nameField.clearButtonMode = .whileEditing
        nameField.returnKeyType = .done
        nameField.addAction(UIAction { [weak self] _ in self?.nameField.resignFirstResponder() }, for: .editingDidEndOnExit)
        nameField.addAction(UIAction { [weak self] _ in self?.finishName() }, for: .editingDidEnd)
        let last = UserDefaults.standard.string(forKey: lastKey)
        showGroup(groups.first { $0.id == last } ?? ModelGroupStore.selected ?? groups.first ?? group)
        loader = Task { [weak self] in
            guard let listed = try? await ApelinService.app.agentAccountsWithKnownModels(), let self, !Task.isCancelled else { return }
            for account in EnabledModels.accounts(from: listed) {
                labels[AccountPreferences.storageKey(provider: account.provider, storeID: account.storeID)] = AccountNames.groupTitle(for: account)
            }
            if !tableView.isEditing { tableView.reloadSections(IndexSet(integer: sections.count - 1), with: .none) }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        nameField.resignFirstResponder()
        super.viewWillDisappear(animated)
    }

    private func finishName() {
        let name = (nameField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != group.name else { nameField.text = group.name; return }
        group.name = name
        persist()
        nameField.text = group.name
        if sections.first == .current { tableView.reloadSections(IndexSet(integer: 0), with: .none) }
    }

    private func showGroup(_ value: AgentModelGroup) {
        tableView.setEditing(false, animated: false)
        group = value
        nameField.text = group.name
        if !group.members.isEmpty { UserDefaults.standard.set(group.id, forKey: lastKey) }
        configureMenu()
        tableView.reloadData()
        tableView.setContentOffset(CGPoint(x: 0, y: -tableView.adjustedContentInset.top), animated: false)
    }

    private func uniqueName(_ base: String) -> String {
        var result = base
        var suffix = 2
        while groups.contains(where: { $0.name == result }) {
            result = "\(base) \(suffix)"
            suffix += 1
        }
        return result
    }

    private func configureMenu() {
        var actions = [UIAction(title: String(localized: "New Model Group"), image: UIImage(systemName: "plus")) { [weak self] _ in
            guard let self else { return }
            nameField.resignFirstResponder()
            showGroup(AgentModelGroup(name: uniqueName(String(localized: "New Model Group")), members: []))
            nameField.becomeFirstResponder()
            nameField.selectAll(nil)
        }]
        if !group.members.isEmpty {
            actions.append(UIAction(title: String(localized: "Duplicate Group"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                guard let self else { return }
                nameField.resignFirstResponder()
                let copy = AgentModelGroup(name: uniqueName(group.name), members: group.members, strategy: group.strategy, fallbackPolicy: group.fallbackPolicy)
                if change({ $0.append(copy) }) { showGroup(copy) }
            })
            actions.append(UIAction(title: String(localized: "Delete Group"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                self?.confirmDelete()
            })
        }
        let item = UIBarButtonItem(image: UIImage(systemName: "ellipsis.circle"), menu: UIMenu(children: actions))
        item.accessibilityLabel = String(localized: "Model Group Actions")
        navigationItem.rightBarButtonItem = item
    }

    private func confirmDelete() {
        nameField.resignFirstResponder()
        let id = group.id
        let alert = UIAlertController(title: String(localized: "Delete this model group?"), message: group.name, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Delete"), style: .destructive) { [weak self] _ in
            guard let self, self.change({ $0.removeAll { $0.id == id } }) else { return }
            if groups.isEmpty { UserDefaults.standard.removeObject(forKey: lastKey) }
            showGroup(groups.first ?? AgentModelGroup(name: String(localized: "Default Model Group"), members: []))
        })
        present(alert, animated: true)
    }

    private func change(_ update: (inout [AgentModelGroup]) -> Void) -> Bool {
        do {
            try ModelGroupStore.change(update)
            groups = ModelGroupStore.groups
            return true
        } catch {
            presentNotice(title: "Unable to Save Model Groups", message: error.readableMessage)
            return false
        }
    }

    // 空草稿不进入聊天选择器，编辑不改变聊天选择。
    private func persist() {
        guard !group.members.isEmpty else { return }
        let value = group
        if change({ list in
            if let index = list.firstIndex(where: { $0.id == value.id }) { list[index] = value }
            else { list.append(value) }
        }) {
            UserDefaults.standard.set(value.id, forKey: lastKey)
        } else if let saved = groups.first(where: { $0.id == value.id }) {
            group = saved
        } else {
            group.members = []
        }
    }

    override func numberOfSections(in tableView: UITableView) -> Int { sections.count }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch sections[section] {
        case .current, .name: 1
        case .strategy, .policy: 2
        case .members: group.members.count + 1
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch sections[section] {
        case .current: String(localized: "Current Model Group")
        case .name: String(localized: "Name")
        case .strategy: String(localized: "Strategy")
        case .policy: String(localized: "Fallback Policy")
        case .members: nil
        }
    }

    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard sections[section] == .members else { return nil }
        let label = UILabel()
        label.font = .preferredFont(forTextStyle: .footnote)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.accessibilityTraits.insert(.header)
        label.text = String(localized: "Models") + " (\(group.members.count))"
        let edit = UIButton(type: .system)
        edit.setTitle(tableView.isEditing ? String(localized: "Done") : String(localized: "Edit"), for: .normal)
        edit.isHidden = group.members.count < 2
        edit.addAction(UIAction { [weak self, weak edit] _ in
            guard let self else { return }
            nameField.resignFirstResponder()
            tableView.setEditing(!tableView.isEditing, animated: true)
            edit?.setTitle(tableView.isEditing ? String(localized: "Done") : String(localized: "Edit"), for: .normal)
        }, for: .touchUpInside)
        let header = UIStackView(arrangedSubviews: [label, edit])
        header.isLayoutMarginsRelativeArrangement = true
        header.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
        header.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return header
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch sections[section] {
        case .strategy:
            return group.strategy == .fallback ? String(localized: "Try models in order, starting with the first available model.") : String(localized: "Rotate the starting model with each request.")
        case .policy:
            return group.fallbackPolicy == .default ? String(localized: "Switch on rate limits or account errors. Retry temporary network or server errors first.") : String(localized: "Switch without retrying when fallback is possible.")
        case .members:
            if group.members.isEmpty { return nil }
            if group.members.count == 1 { return String(localized: "Keep at least one model in a saved group.") }
            return group.strategy == .fallback ? String(localized: "Drag to reorder. The first available model has priority.") : String(localized: "Drag to change the rotation order.")
        default: return nil
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = cell.defaultContentConfiguration()
        let row = indexPath.row
        switch sections[indexPath.section] {
        case .current:
            var config = UIButton.Configuration.plain()
            config.title = group.name
            config.image = UIImage(systemName: "chevron.up.chevron.down")
            config.imagePlacement = .trailing
            config.imagePadding = 10
            let button = UIButton(configuration: config)
            button.contentHorizontalAlignment = .leading
            button.showsMenuAsPrimaryAction = true
            button.menu = UIMenu(children: groups.map { item in
                UIAction(title: item.name, state: item.id == group.id ? .on : .off) { [weak self] _ in
                    guard let self, item.id != group.id else { return }
                    nameField.resignFirstResponder()
                    showGroup(item)
                }
            })
            return fieldCell(button)
        case .name: return fieldCell(nameField)
        case .strategy, .policy:
            let routing = sections[indexPath.section] == .strategy
            let selected = (routing ? group.strategy == .fallback : group.fallbackPolicy == .default) == (row == 0)
            if routing {
                content.text = row == 0 ? String(localized: "Fallback") : String(localized: "Round Robin")
                content.image = UIImage(systemName: row == 0 ? "arrow.down.circle.fill" : "arrow.triangle.branch")
                content.imageProperties.tintColor = row == 0 ? .systemBlue : .systemOrange
            } else {
                content.text = row == 0 ? String(localized: "Default") : String(localized: "Always")
                content.image = UIImage(systemName: row == 0 ? "shield.fill" : "repeat.circle.fill")
                content.imageProperties.tintColor = row == 0 ? .systemCyan : .systemTeal
            }
            cell.accessibilityTraits.insert(.button)
            if selected {
                cell.accessoryType = .checkmark
                cell.editingAccessoryType = .checkmark
                cell.accessibilityTraits.insert(.selected)
            }
        case .members:
            if row == group.members.count {
                content.text = String(localized: "Add Models")
                content.textProperties.color = view.tintColor
                content.image = UIImage(systemName: "plus.circle")
                cell.accessibilityTraits.insert(.button)
            } else {
                let member = group.members[row]
                content.text = member.model
                content.secondaryText = labels[member.groupAccountKey] ?? member.groupAccountTitle
                content.image = UIImage(systemName: "\(row + 1).circle")
                cell.showsReorderControl = true
                cell.selectionStyle = .none
            }
        }
        cell.contentConfiguration = content
        return cell
    }

    private func fieldCell(_ field: UIView) -> UITableViewCell {
        let cell = UITableViewCell()
        cell.selectionStyle = .none
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(field)
        let margins = cell.contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: margins.leadingAnchor), field.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            field.topAnchor.constraint(equalTo: margins.topAnchor), field.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
            field.heightAnchor.constraint(greaterThanOrEqualToConstant: 26),
        ])
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        nameField.resignFirstResponder()
        switch sections[indexPath.section] {
        case .strategy: group.strategy = indexPath.row == 0 ? .fallback : .roundRobin
        case .policy: group.fallbackPolicy = indexPath.row == 0 ? .default : .always
        case .members where indexPath.row == group.members.count:
            tableView.setEditing(false, animated: false)
            let picker = GroupMemberPicker(style: .insetGrouped)
            picker.existing = group.members
            picker.didAdd = { [weak self] additions in
                guard let self else { return }
                group.members.append(contentsOf: additions)
                persist()
                configureMenu()
                self.tableView.reloadData()
            }
            let nav = UINavigationController(rootViewController: picker)
            nav.modalPresentationStyle = .formSheet
            present(nav, animated: true)
            return
        default: return
        }
        persist()
        tableView.reloadData()
    }

    override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        sections[indexPath.section] == .members && group.members.count > 1 && indexPath.row < group.members.count
    }
    override func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
        self.tableView(tableView, canEditRowAt: indexPath)
    }
    override func tableView(_ tableView: UITableView, targetIndexPathForMoveFromRowAt source: IndexPath, toProposedIndexPath proposed: IndexPath) -> IndexPath {
        proposed.section == source.section && proposed.row < group.members.count ? proposed : source
    }
    override func tableView(_ tableView: UITableView, moveRowAt source: IndexPath, to destination: IndexPath) {
        let member = group.members.remove(at: source.row)
        group.members.insert(member, at: destination.row)
        persist()
        DispatchQueue.main.async { [weak self] in self?.tableView.reloadData() }
    }
    override func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        guard editingStyle == .delete, self.tableView(tableView, canEditRowAt: indexPath) else { return }
        group.members.remove(at: indexPath.row)
        persist()
        if group.members.count < 2 { tableView.setEditing(false, animated: false) }
        tableView.reloadData()
    }
}

private final class GroupMemberPicker: TableController, UISearchResultsUpdating {
    var existing: [WorkflowModel] = []
    var didAdd: (([WorkflowModel]) -> Void)?
    private struct Account {
        let name: String
        let models: [WorkflowModel]
    }
    private func alreadyAdded(_ model: WorkflowModel) -> Bool {
        existing.contains { $0.model == model.model && $0.groupAccountKey == model.groupAccountKey }
    }

    private var accounts: [Account] = []
    private var visible: [Account] = []
    private var selected: [WorkflowModel] = []
    private let search = UISearchController(searchResultsController: nil)
    private var loader: Task<Void, Never>?
    deinit { loader?.cancel() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Add Models")
        navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in self?.navigationController?.dismiss(animated: true) })
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            let callback = didAdd
            let additions = selected
            navigationController?.dismiss(animated: true) { callback?(additions) }
        })
        navigationItem.rightBarButtonItem?.isEnabled = false
        search.obscuresBackgroundDuringPresentation = false
        search.searchBar.placeholder = String(localized: "Search Models")
        search.searchResultsUpdater = self
        navigationItem.searchController = search
        navigationItem.hidesSearchBarWhenScrolling = false
        definesPresentationContext = true
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        tableView.backgroundView = spinner
        loader = Task { [weak self] in
            do {
                let listed = try await ApelinService.app.agentAccountsWithKnownModels()
                guard let self, !Task.isCancelled else { return }
                var seen = Set<WorkflowModel>()
                for account in EnabledModels.accounts(from: listed) {
                    let models = (account.models ?? []).map { WorkflowModel(provider: account.provider, model: $0, accountID: account.storeID) }.filter { seen.insert($0).inserted }
                    if !models.isEmpty { accounts.append(Account(name: AccountNames.groupTitle(for: account), models: models)) }
                }
                updateSearchResults(for: search)
            } catch {
                guard let self, !Task.isCancelled else { return }
                tableView.backgroundView = nil
                presentNotice(title: "Models Unavailable", message: error.readableMessage)
            }
        }
    }

    func updateSearchResults(for searchController: UISearchController) {
        let query = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        visible = accounts.compactMap { account in
            if query.isEmpty || account.name.localizedCaseInsensitiveContains(query) { return account }
            let matches = account.models.filter { $0.model.localizedCaseInsensitiveContains(query) }
            return matches.isEmpty ? nil : Account(name: account.name, models: matches)
        }
        let empty = UILabel()
        empty.textAlignment = .center
        empty.textColor = .secondaryLabel
        empty.text = accounts.isEmpty ? String(localized: "Models Unavailable") : String(localized: "No Results")
        tableView.backgroundView = visible.isEmpty ? empty : nil
        tableView.reloadData()
    }

    override func numberOfSections(in tableView: UITableView) -> Int { visible.count }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { visible[section].name }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { visible[section].models.count }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let model = visible[indexPath.section].models[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "choice") ?? UITableViewCell(style: .default, reuseIdentifier: "choice")
        var content = cell.defaultContentConfiguration()
        content.text = model.model
        let locked = alreadyAdded(model)
        let checked = locked || selected.contains(model)
        content.textProperties.color = locked ? .secondaryLabel : .label
        cell.contentConfiguration = content
        cell.accessoryType = checked ? .checkmark : .none
        cell.selectionStyle = locked ? .none : .default
        cell.accessibilityTraits = locked ? [.selected, .notEnabled] : (checked ? [.button, .selected] : .button)
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let model = visible[indexPath.section].models[indexPath.row]
        guard !alreadyAdded(model) else { return }
        if let index = selected.firstIndex(of: model) { selected.remove(at: index) }
        else { selected.append(model) }
        navigationItem.rightBarButtonItem?.isEnabled = !selected.isEmpty
        tableView.reloadRows(at: [indexPath], with: .none)
    }
}
