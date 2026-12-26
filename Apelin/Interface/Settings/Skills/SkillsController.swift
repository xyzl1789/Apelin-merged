import ApelinCore
import ApelinProtocol
import SPIndicator
import Then
import UIKit
import UniformTypeIdentifiers

/// Settings ▸ Agent ▸ Skills: every skill a chat is offered — Apelin's own,
/// then those in the skills folder — and what in that folder is not offered
/// as it stands. The list is the agent worker's (`agentSkillList`), read as
/// a session reads it. A skill opens its instructions; the plus copies one
/// in from Files (`SkillFolder`) or from a public repository on GitHub
/// (`GitHubSkillsController`); a skill of the folder, or a problem, is
/// removed with a trailing swipe after a confirmation.
final class SkillsController: TableController, UISearchResultsUpdating {
    private enum Section: Hashable {
        case builtIn
        case user
        case problems
    }

    private enum Row: Equatable {
        case skill(AgentSkill)
        case problem(AgentSkillProblem)
        case empty
    }

    private lazy var dataSource = TableDataSource<Section, String, Row>(
        tableView: tableView,
        identifier: { row in
            switch row {
            case let .skill(skill): "skill:" + skill.name
            case let .problem(problem): "problem:" + (problem.location ?? "") + "\u{1f}" + problem.message
            case .empty: "empty"
            }
        },
    ) { [weak self] table, _, row in
        self?.cell(in: table, row: row)
    }

    private let folder = SkillFolder(root: DataFolder.app.root.appendingPathComponent("skills", isDirectory: true))
    private var listing: AgentSkillListResponse?
    private var loader: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private lazy var searchController = UISearchController(searchResultsController: nil)

    init() {
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Skills")
        navigationItem.backButtonDisplayMode = .minimal
        searchController.searchResultsUpdater = self
        searchController.obscuresBackgroundDuringPresentation = false
        searchController.searchBar.placeholder = "搜索技能名称或说明"
        navigationItem.searchController = searchController
        navigationItem.hidesSearchBarWhenScrolling = false
        let importButton = UIBarButtonItem(
            systemItem: .add,
            menu: UIMenu(children: [
                UIAction(title: String(localized: "From Files…"), image: UIImage(systemName: "folder")) { [weak self] _ in
                    self?.pickSkill()
                },
                UIAction(title: String(localized: "From GitHub…"), image: UIImage(systemName: "link")) { [weak self] _ in
                    self?.importFromGitHub()
                },
            ]),
        ).then { $0.accessibilityLabel = String(localized: "Import Skill") }
        let manageButton = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis.circle"),
            menu: UIMenu(children: [
                UIAction(title: "启用全部技能", image: UIImage(systemName: "checkmark.circle")) { [weak self] _ in
                    self?.confirmBulkToggle(enabled: true)
                },
                UIAction(title: "停用全部技能", image: UIImage(systemName: "xmark.circle")) { [weak self] _ in
                    self?.confirmBulkToggle(enabled: false)
                },
            ]),
        ).then { $0.accessibilityLabel = "批量管理技能" }
        navigationItem.rightBarButtonItems = [importButton, manageButton]
        dataSource.allowsEditing = true
        tableView.register(UserSkillCell.self, forCellReuseIdentifier: UserSkillCell.reuseIdentifier)
        dataSource.headerTitle = { section in
            switch section {
            case .builtIn: String(localized: "Built-in")
            case .user: String(localized: "Your Skills")
            case .problems: String(localized: "Problems")
            }
        }
        dataSource.footerTitle = { section in
            switch section {
            case .user:
                String(localized: """
                Import a folder that holds a SKILL.md or a Markdown file from Files, or skills from a public \
                repository on GitHub. Every chat is offered these skills, and the agent reads one when a task \
                matches its description.
                """)
            case .builtIn, .problems: nil
            }
        }
        tableView.backgroundView = LoadingView()
        refreshControl = UIRefreshControl().then {
            $0.addAction(UIAction { [weak self] _ in self?.load() }, for: .valueChanged)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        load()
    }

    /// Reads the list again; a problem the agent finds at one of the places
    /// in `check`, just imported, is shown.
    @objc private dynamic func load(then check: [String] = []) {
        let query = searchController.searchBar.text?.trimmingCharacters(in: .whitespacesAndNewlines)
        load(query: query?.isEmpty == true ? nil : query, then: check)
    }

    private func load(query: String?, then check: [String] = []) {
        loader?.cancel()
        dataSource.beginLoad()
        loader = Task { [weak self] in
            do {
                let first = try await ApelinService.app.agentSkillList(
                    includeBodies: false,
                    query: query,
                    offset: 0,
                    limit: 100,
                )
                var skills = first.skills
                var nextOffset = skills.count
                var hasMore = first.hasMore
                while hasMore, !Task.isCancelled {
                    let page = try await ApelinService.app.agentSkillList(
                        includeBodies: false,
                        query: query,
                        offset: nextOffset,
                        limit: 100,
                    )
                    guard !page.skills.isEmpty else { break }
                    skills.append(contentsOf: page.skills)
                    nextOffset = skills.count
                    hasMore = page.hasMore
                }
                let listing = AgentSkillListResponse(
                    skills: skills,
                    problems: first.problems,
                    total: first.total,
                    offset: 0,
                    hasMore: false,
                    omittedProblems: first.omittedProblems,
                )
                guard !Task.isCancelled, let self else { return }
                show(listing)
                if let problem = listing.problems.first(where: { $0.location.map(check.contains) == true }) {
                    presentNotice(title: "Check This Skill", message: problem.message)
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                refreshControl?.endRefreshing()
                if listing == nil {
                    tableView.backgroundView = EmptyStateView(
                        symbolName: "exclamationmark.triangle",
                        title: String(localized: "Error"),
                        text: ToolchainController.unavailableText(error),
                    )
                }
            }
        }
    }

    func updateSearchResults(for searchController: UISearchController) {
        searchTask?.cancel()
        let query = searchController.searchBar.text?.trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self else { return }
            load(query: query?.isEmpty == true ? nil : query)
        }
    }

    private func show(_ listing: AgentSkillListResponse) {
        self.listing = listing
        refreshControl?.endRefreshing()
        tableView.backgroundView = nil
        let user = listing.skills.filter { $0.source == .user }.map(Row.skill)
        var sections: [(Section, [Row])] = [
            (.builtIn, listing.skills.filter { $0.source == .builtIn }.map(Row.skill)),
            (.user, user.isEmpty ? [.empty] : user),
        ]
        if !listing.problems.isEmpty {
            sections.append((.problems, listing.problems.map(Row.problem)))
        }
        dataSource.update(sections, reconfigure: true)
    }

    private func cell(in tableView: UITableView, row: Row) -> UITableViewCell {
        if case let .skill(skill) = row, skill.source == .user {
            let cell = (tableView.dequeueReusableCell(withIdentifier: UserSkillCell.reuseIdentifier) as? UserSkillCell)
                ?? UserSkillCell(style: .default, reuseIdentifier: UserSkillCell.reuseIdentifier)
            cell.configure(skill) { [weak self] in self?.toggle(skill) }
            return cell
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: "skill")
            ?? UITableViewCell(style: .subtitle, reuseIdentifier: "skill")
        var content = UIListContentConfiguration.stackedValueCell()
        switch row {
        case let .skill(skill):
            content = .explanatoryCell()
            content.text = skill.name
            content.textProperties.numberOfLines = 1
            content.secondaryText = skill.description
            content.secondaryTextProperties.numberOfLines = 2
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
        case let .problem(problem):
            content.text = problem.location ?? String(localized: "Skills Folder")
            content.secondaryText = problem.message
            content.secondaryTextProperties.numberOfLines = 0
            cell.accessoryType = .none
            cell.selectionStyle = .none
        case .empty:
            content.text = String(localized: "No skills yet")
            content.textProperties.color = .secondaryLabel
            cell.accessoryType = .none
            cell.selectionStyle = .none
        }
        content.leadingGlyph(.skills)
        cell.contentConfiguration = content
        return cell
    }

    private func confirmBulkToggle(enabled: Bool) {
        let alert = UIAlertController(
            title: enabled ? "启用全部用户技能？" : "停用全部用户技能？",
            message: enabled ? "所有用户技能都将在后续对话中提供。" : "所有用户技能都将从后续对话的技能列表中隐藏。",
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: enabled ? "全部启用" : "全部停用", style: enabled ? .default : .destructive) { [weak self] _ in
            self?.bulkToggle(enabled: enabled)
        })
        present(alert, animated: true)
    }

    private func bulkToggle(enabled: Bool) {
        loader?.cancel()
        loader = Task { [weak self] in
            do {
                var skills: [AgentSkill] = []
                var offset = 0
                var hasMore = true
                while hasMore, !Task.isCancelled {
                    let page = try await ApelinService.app.agentSkillList(
                        includeBodies: false,
                        source: .user,
                        offset: offset,
                        limit: 100,
                    )
                    skills.append(contentsOf: page.skills)
                    hasMore = page.hasMore
                    offset += page.skills.count
                    if page.skills.isEmpty { break }
                }
                let locations = skills.compactMap(\.location)
                guard !locations.isEmpty else {
                    self?.presentNotice(title: "No Skills Found", message: "Import skills first to enable or disable all user skills at once.")
                    return
                }
                try SkillActivationStore(root: DataFolder.app.root).setEnabled(enabled, for: locations)
                guard let self else { return }
                SPIndicator.present(
                    title: enabled ? "已启用全部技能" : "已停用全部技能",
                    preset: .done,
                    haptic: .success,
                )
                load()
            } catch {
                guard !Task.isCancelled else { return }
                self?.presentNotice(title: "Unable to Update", message: error.readableMessage)
            }
        }
    }

    private func toggle(_ skill: AgentSkill) {
        guard skill.source == .user, let location = skill.location else { return }
        do {
            try SkillActivationStore(root: DataFolder.app.root).setEnabled(!skill.isEnabled, for: location)
            SPIndicator.present(
                title: skill.isEnabled ? "已停用技能" : "已启用技能",
                preset: .done,
                haptic: .success,
            )
            load()
        } catch {
            presentNotice(title: "Unable to Update", message: error.readableMessage)
        }
    }

    override func tableView(_: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        if case .skill = dataSource.value(at: indexPath) {
            return true
        }
        return false
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard case let .skill(skill)? = dataSource.value(at: indexPath) else { return }
        Task { [weak self] in
            do {
                let detail = try await ApelinService.app.agentSkillList(
                    includeBodies: true,
                    name: skill.name,
                    source: skill.source,
                    limit: 1,
                )
                guard let self, let fullSkill = detail.skills.first else { return }
                navigationController?.pushViewController(SkillTextController(skill: fullSkill), animated: true)
            } catch {
                self?.presentNotice(title: "Unable to Read Skill", message: error.readableMessage)
            }
        }
    }

    /// What a swipe at `indexPath` removes: a skill of the folder, or a
    /// problem's place in it; nil for a built-in.
    private func removable(at indexPath: IndexPath) -> (location: String, name: String)? {
        switch dataSource.value(at: indexPath) {
        case let .skill(skill): skill.location.map { ($0, skill.name) }
        case let .problem(problem): problem.location.map { ($0, $0) }
        default: nil
        }
    }

    override func tableView(_: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle {
        removable(at: indexPath) == nil ? .none : .delete
    }

    override func tableView(
        _: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath,
    ) -> UISwipeActionsConfiguration? {
        guard let target = removable(at: indexPath) else { return nil }
        let delete = UIContextualAction(
            style: .destructive,
            title: String(localized: "Remove"),
        ) { [weak self] _, _, completion in
            // the row goes when the list is read again
            completion(false)
            self?.confirmRemoval(of: target.location, named: target.name)
        }
        delete.image = UIImage(systemName: "trash")
        return UISwipeActionsConfiguration(actions: [delete])
    }

    // MARK: - Changes

    @objc private dynamic func confirmRemoval(of location: String, named name: String) {
        presentConfirmation(
            title: "Remove \(name)?",
            message: "Its files are removed from the skills folder, and chats are no longer offered it.",
            confirmTitle: "Remove",
            destructive: true,
        ) { [weak self] in
            self?.remove(location)
        }
    }

    @objc private dynamic func remove(_ location: String) {
        let folder = folder
        Task { [weak self] in
            do {
                try await Task.detached { try folder.remove(location) }.value
                SPIndicator.present(title: String(localized: "Removed"), preset: .done, haptic: .success)
            } catch {
                self?.presentNotice(title: "Unable to Remove Skill", message: error.readableMessage)
            }
            self?.load()
        }
    }

    /// From GitHub…: skills from a public repository, chosen on a sheet.
    @objc private dynamic func importFromGitHub() {
        let page = GitHubSkillsController(folder: folder, listing: listing)
        page.onImport = { [weak self] locations in
            self?.load(then: locations)
        }
        presentPageAsFormSheet(page)
    }

    @objc private dynamic func pickSkill() {
        let markdown = UTType(filenameExtension: "md", conformingTo: .text) ?? .plainText
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder, markdown], asCopy: false)
        picker.delegate = self
        present(picker, animated: true)
    }

    /// Copies the pick in, asking first before it replaces a skill of the
    /// same place; afterwards a problem the agent finds with it is shown.
    @objc private dynamic func add(_ url: URL, replacing: Bool) {
        let target = folder.root
        Task { [weak self] in
            do {
                try DataFolder.app.makeLevels(to: target)
                let location = try await SecurityScopedFileReader.coordinateRead(at: url) { local in
                    try SkillFolder(root: target).add(local, replacing: replacing)
                }
                SPIndicator.present(title: String(localized: "Imported"), preset: .done, haptic: .success)
                self?.load(then: [location])
            } catch let SkillFolder.Failure.exists(location) {
                self?.presentConfirmation(
                    title: "Replace \(location)?",
                    message: "The skills folder already has a skill here. Replacing it removes its files.",
                    confirmTitle: "Replace",
                    destructive: true,
                ) { [weak self] in
                    self?.add(url, replacing: true)
                }
            } catch let failure as SkillFolder.Failure {
                switch failure {
                case .tooLarge:
                    self?.presentNotice(
                        title: "Unable to Import Skill",
                        message: "A skill can hold up to 2,000 files and 32 MB.",
                    )
                case .emptyFrontmatter:
                    // From GitHub… says the same of such a skill.
                    self?.presentNotice(
                        title: "Unable to Import Skill",
                        message: "Its SKILL.md has no one-line description, which chats need to know when to use it.",
                    )
                default:
                    self?.presentNotice(
                        title: "Unable to Import Skill",
                        message: "Choose a folder that holds a SKILL.md, or a Markdown file.",
                    )
                }
            } catch {
                self?.presentNotice(title: "Unable to Import Skill", message: error.readableMessage)
            }
        }
    }
}

extension SkillsController: UIDocumentPickerDelegate {
    @objc dynamic func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        add(url, replacing: false)
    }
}

private final class UserSkillCell: UITableViewCell {
    static let reuseIdentifier = "user-skill"

    private let activationButton = UIButton(type: .system)
    private let disabledSlash = CAShapeLayer()
    private let disabledSlashView = UIView()
    private let skillContent = UIListContentView(configuration: .explanatoryCell())
    private var onToggle: (() -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        accessoryType = .disclosureIndicator
        activationButton.translatesAutoresizingMaskIntoConstraints = false
        skillContent.translatesAutoresizingMaskIntoConstraints = false
        disabledSlash.fillColor = nil
        disabledSlash.strokeColor = UIColor.systemRed.cgColor
        disabledSlash.lineWidth = 2.4
        disabledSlash.lineCap = .round
        disabledSlash.lineJoin = .round
        disabledSlash.isHidden = true
        disabledSlashView.isUserInteractionEnabled = false
        disabledSlashView.isHidden = true
        disabledSlashView.layer.addSublayer(disabledSlash)
        contentView.addSubview(activationButton)
        contentView.addSubview(skillContent)
        contentView.addSubview(disabledSlashView)
        NSLayoutConstraint.activate([
            activationButton.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            activationButton.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            activationButton.widthAnchor.constraint(equalToConstant: 44),
            activationButton.heightAnchor.constraint(equalToConstant: 44),
            skillContent.leadingAnchor.constraint(equalTo: activationButton.trailingAnchor, constant: 8),
            skillContent.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            skillContent.topAnchor.constraint(equalTo: contentView.layoutMarginsGuide.topAnchor),
            skillContent.bottomAnchor.constraint(equalTo: contentView.layoutMarginsGuide.bottomAnchor),
        ])
        activationButton.addTarget(self, action: #selector(toggle), for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(style:reuseIdentifier:)")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset = max(9, (activationButton.bounds.width - SettingsGlyph.size.width) / 2 - 1)
        let slash = UIBezierPath()
        slash.move(to: CGPoint(x: inset, y: activationButton.bounds.maxY - inset))
        slash.addLine(to: CGPoint(x: activationButton.bounds.maxX - inset, y: inset))
        disabledSlashView.frame = activationButton.frame
        disabledSlash.frame = disabledSlashView.bounds
        disabledSlash.path = slash.cgPath
    }

    func configure(_ skill: AgentSkill, onToggle: @escaping () -> Void) {
        self.onToggle = onToggle
        var content = UIListContentConfiguration.explanatoryCell()
        content.text = skill.name
        content.textProperties.numberOfLines = 1
        content.secondaryText = skill.description
        content.secondaryTextProperties.numberOfLines = 2
        skillContent.configuration = content

        activationButton.setImage(SettingsGlyph.skills.image, for: .normal)
        activationButton.tintColor = .label
        disabledSlash.isHidden = skill.isEnabled
        disabledSlashView.isHidden = skill.isEnabled
        activationButton.accessibilityLabel = (skill.isEnabled ? "停用技能" : "启用技能") + "，" + skill.name
        activationButton.accessibilityValue = skill.isEnabled ? "已启用" : "已停用"
        activationButton.accessibilityHint = "轻点以切换该技能在对话中的可用状态"
    }

    @objc private func toggle() {
        onToggle?()
    }
}
