import ApelinCore
import ApelinProtocol
import UIKit
import UniformTypeIdentifiers

/// Shows the local icon even when no repository is linked. Only an explicit
/// Push checks GitHub, and only its confirmation sends the PNG.
@MainActor
final class DistributionIconController: TableController, UIDocumentPickerDelegate {
    private enum Row: Int, CaseIterable {
        case localFile, repository, destination, chooseImage, push
    }

    private let projectName: String
    private var icon: DistributionIconFile
    private var repository: DistributionRepository?
    private let onChange: () -> Void
    private var artwork: UIImageView?
    @objc private dynamic var busy = false
    @objc private dynamic var available = true

    init(projectName: String, icon: DistributionIconFile, repository: DistributionRepository?, onChange: @escaping () -> Void) {
        self.projectName = projectName
        self.icon = icon
        self.repository = repository
        self.onChange = onChange
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(projectName:icon:repository:onChange:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Image")
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "PackageIcon")
        let header = UIView(frame: CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 156))
        let image = UIImageView(image: UIImage(data: icon.png))
        image.contentMode = .scaleAspectFit
        image.translatesAutoresizingMaskIntoConstraints = false
        image.isAccessibilityElement = true
        image.accessibilityLabel = String(localized: "Image")
        image.accessibilityTraits = .image
        header.addSubview(image)
        NSLayoutConstraint.activate([
            image.centerXAnchor.constraint(equalTo: header.centerXAnchor),
            image.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 128),
            image.heightAnchor.constraint(equalTo: image.widthAnchor),
        ])
        tableView.tableHeaderView = header
        artwork = image
    }

    func updateRepository(_ repository: DistributionRepository?) {
        self.repository = repository
        if isViewLoaded { tableView.reloadData() }
    }

    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { Row.allCases.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "PackageIcon", for: indexPath)
        guard let row = Row(rawValue: indexPath.row) else { return cell }
        var content = UIListContentConfiguration.stackedValueCell()
        content.secondaryTextProperties.numberOfLines = 0
        var action = false
        var enabled = false
        switch row {
        case .localFile:
            content.text = String(localized: "File")
            content.secondaryText = icon.png.isEmpty ? "尚未导入本地图标" : icon.localPath
        case .repository:
            content.text = String(localized: "GitHub Repository")
            content.secondaryText = repository?.fullName ?? String(localized: "No Package Repository")
        case .destination:
            content.text = String(localized: "Path")
            content.secondaryText = icon.repositoryPath
        case .chooseImage:
            content.text = String(localized: "Choose Icon…")
            action = true
            enabled = available && !busy
        case .push:
            content.text = String(localized: "Publish to Repository")
            action = true
            enabled = available && !busy && !icon.png.isEmpty && repository != nil
            if busy {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                cell.accessoryView = spinner
            }
        }
        if row != .push || !busy { cell.accessoryView = nil }
        if action { content.textProperties.color = enabled ? .tintColor : .tertiaryLabel }
        cell.contentConfiguration = content
        cell.selectionStyle = enabled ? .default : .none
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = content.text
        cell.accessibilityValue = content.secondaryText
        cell.accessibilityTraits = action ? (enabled ? .button : [.button, .notEnabled]) : .staticText
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard available, !busy, presentedViewController == nil else { return }
        switch Row(rawValue: indexPath.row) {
        case .chooseImage:
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.image], asCopy: false)
            picker.delegate = self
            present(picker, animated: true)
        case .push:
            checkBeforePushing()
        default:
            break
        }
    }

    func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard available, !busy, let url = urls.first else { return }
        let name = projectName
        let current = icon
        updateBusyState(true)
        Task { [weak self] in
            guard let self else { return }
            defer { updateBusyState(false) }
            do {
                let png = try await Task.detached { try DistributionIconFile.importImage(url) }.value
                if current.png.isEmpty {
                    guard await DistributionProject.sourcePackageID(named: name) == current.packageID else {
                        throw DistributionIconFile.FileError.changed
                    }
                } else {
                    _ = try await checkedIcon()
                }
                icon = try await Task.detached { try current.replace(with: png, in: name) }.value
                artwork?.image = UIImage(data: icon.png)
                onChange()
            } catch {
                if canPresentIconNotice {
                    presentNotice(title: "Unable to Import Image", message: error.readableMessage)
                }
            }
        }
    }

    /// The preview may outlive an edit to the project or its package ID.
    /// Do not upload or replace any different file under that old choice.
    private func checkedIcon() async throws -> DistributionIconFile {
        guard let found = await DistributionProject.icon(named: projectName),
              found.packageID == icon.packageID, found.png == icon.png
        else {
            available = false
            onChange()
            throw DistributionIconFile.FileError.changed
        }
        return found
    }

    @objc private dynamic var canPresentIconNotice: Bool {
        viewIfLoaded?.window != nil && navigationController?.topViewController === self && presentedViewController == nil
    }

    @objc private dynamic func checkBeforePushing() {
        guard let repository, !icon.png.isEmpty, !busy else { return }
        updateBusyState(true)
        Task { [weak self] in
            guard let self else { return }
            defer { updateBusyState(false) }
            do {
                let current = try await checkedIcon()
                let sha = DistributionIcon.blobSHA(current.png)
                let state = try await ApelinService.app.distributionIconStatus(packageID: current.packageID)
                guard canPresentIconNotice else { return }
                guard state.repository.caseInsensitiveCompare(repository.fullName) == .orderedSame,
                      state.path == current.repositoryPath, state.packageID == current.packageID
                else {
                    updateRepository(try? await ApelinService.app.distributionRepositoryList(repositories: false).linked)
                    throw ApelinError(.conflict, String(localized: "Check the information you entered and try again."))
                }
                let location = destination(of: state)
                guard state.blobSHA != sha else {
                    presentNotice(title: "No changes", message: location)
                    return
                }
                let replacing = state.blobSHA != nil
                let request = DistributionPublishIconRequest(packageID: current.packageID, expected: state, image: current.png, imageSHA: sha)
                presentConfirmation(
                    title: replacing ? "Replace \(state.path)?" : "Publish to \(state.repository)?",
                    message: String.LocalizationValue(location),
                    confirmTitle: replacing ? "Replace" : "Add",
                    destructive: replacing,
                ) { [weak self] in
                    self?.push(request)
                }
            } catch {
                if canPresentIconNotice {
                    presentNotice(title: "Unable to Publish", message: error.readableMessage)
                }
            }
        }
    }

    private func push(_ request: DistributionPublishIconRequest) {
        guard !busy else { return }
        updateBusyState(true)
        Task { [weak self] in
            guard let self else { return }
            defer { updateBusyState(false) }
            do {
                _ = try await checkedIcon()
                let result = try await ApelinService.app.distributionPublishIcon(request)
                if canPresentIconNotice {
                    presentNotice(title: "Published", message: destination(of: result))
                }
            } catch {
                if canPresentIconNotice {
                    presentNotice(title: "Unable to Publish", message: error.readableMessage)
                }
            }
        }
    }

    private func destination(of state: DistributionIconStatus) -> String {
        let repositoryLabel = String(localized: "GitHub Repository")
        let branchLabel = String(localized: "Branch")
        let pathLabel = String(localized: "Path")
        return "\(repositoryLabel): \(state.repository)\n\(branchLabel): \(state.branch)\n\(pathLabel): \(state.path)"
    }

    @objc private dynamic func updateBusyState(_ busy: Bool) {
        self.busy = busy
        tableView.reloadData()
    }
}


@MainActor
final class SourceFilesController: UITableViewController {
    private enum Action {
        case edit, sync, withdraw(DistributionIconStatus)
    }

    private let projectName: String
    private var rows: [(String, String, Action)] = []
    private var linked: DistributionRepository?
    private var snapshot: DistributionIconStatus?
    private var local: DistributionIconFile?
    private var busy = false
    private var summary = "正在读取软件源…"

    init(projectName: String) {
        self.projectName = projectName
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "管理软件源"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "刷新", style: .plain, target: self, action: #selector(refresh))
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refresh()
    }

    @objc private func refresh() { run(nil) }

    private func run(_ action: Action?) {
        guard !busy else { return }
        busy = true
        navigationItem.rightBarButtonItem?.isEnabled = false
        summary = action == nil ? "正在读取软件源…" : "正在处理…"
        rows.removeAll()
        tableView.reloadData()
        Task { [weak self] in
            guard let self else { return }
            defer {
                busy = false
                navigationItem.rightBarButtonItem?.isEnabled = true
                tableView.reloadData()
            }
            var result = ""
            do {
                guard let id = await DistributionProject.sourcePackageID(named: projectName),
                      let filename = DistributionIcon.filename(for: id) else {
                    throw ApelinError(.badRequest, "无法确定唯一包标识符。工作区需先构建发布包。")
                }
                let service = ApelinService.app
                guard let repo = try await service.distributionRepositoryList(repositories: false).linked else {
                    throw ApelinError(.notFound, "请先在设置 → Git 中关联软件源。")
                }
                if let action {
                    guard let state = snapshot, linked == repo, id == state.packageID else {
                        throw ApelinError(.conflict, "项目或软件源已变更，请刷新。")
                    }
                    switch action {
                    case .edit: return
                    case let .withdraw(item):
                        try await service.distributionWithdraw(item)
                        result = "GitHub 已撤回 \(item.path)。索引更新需要时间，本地副本可单独同步。\n"
                    case .sync:
                        let status = try await service.gitStatus(projectID: repo.projectID)
                        let remotes = try await service.gitRemoteList(projectID: repo.projectID).remotes
                        guard status.entries.isEmpty, status.isDetached != true, status.branch == state.branch,
                              status.upstream == "origin/" + state.branch,
                              let url = remotes.first(where: { $0.name == "origin" })?.url,
                              GitHubName.fullName(remoteURL: url)?.lowercased() == repo.fullName.lowercased() else {
                            throw ApelinError(.conflict, "请检查软件源工作区：须无本地改动且跟踪对应的默认分支。")
                        }
                        let handle = try await service.gitPull(projectID: repo.projectID, remote: "origin", strategy: .fastForwardOnly)
                        try await GitSession(projectName: repo.projectName).follow(handle)
                        result = "已快进同步软件源工作区。\n"
                    }
                }
                let files = try await service.distributionInventory(packageID: id)
                guard let icon = files.first, icon.repository == repo.fullName, icon.packageID == id,
                      icon.path == "images/" + filename else { throw ApelinError(.conflict, "软件源已变更，请刷新。") }
                let image = await DistributionProject.icon(named: projectName)
                guard await DistributionProject.sourcePackageID(named: projectName) == id else {
                    throw ApelinError(.conflict, "项目已变更，请刷新。")
                }
                local = image ?? DistributionIconFile(packageID: id, filename: filename, png: Data())
                snapshot = icon
                linked = repo
                summary = result + "\(repo.fullName) · \(icon.branch)\n\(id) · \(files.count - 1) 个已发布包"
                let label: String
                if let sha = icon.blobSHA {
                    if let image {
                        label = sha == DistributionIcon.blobSHA(image.png) ? "已发布，与本地一致" : "已发布，与本地不同"
                    } else { label = "已发布，本地无可用图标" }
                } else { label = "尚未发布" }
                rows.append(("选择或发布图标", label + " · " + icon.path, .edit))
                if icon.blobSHA != nil { rows.append(("撤回图标", icon.path, .withdraw(icon))) }
                rows.append(("同步软件源到本地", "仅快进，不覆盖本地改动", .sync))
                for file in files.dropFirst().reversed() {
                    let parts = file.path.dropLast(4).split(separator: "_")
                    guard parts.count == 3 else { continue }
                    let version = String(parts[1]).replacingOccurrences(of: "%3a", with: ":")
                    rows.append(("撤回 \(version) · \(parts[2])", file.path, .withdraw(file)))
                }
            } catch {
                summary = result + error.readableMessage + "\n请刷新核对远端状态。"
            }
        }
    }

    override func tableView(_: UITableView, titleForHeaderInSection _: Int) -> String? { summary }
    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { rows.count }

    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        let (title, detail, action) = rows[indexPath.row]
        var content = UIListContentConfiguration.subtitleCell()
        content.text = title
        content.secondaryText = detail
        content.secondaryTextProperties.numberOfLines = 0
        if case .withdraw = action { content.textProperties.color = .systemRed }
        if case .edit = action { cell.accessoryType = .disclosureIndicator }
        cell.contentConfiguration = content
        cell.accessibilityTraits = .button
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard !busy, rows.indices.contains(indexPath.row), let snapshot, let linked else { return }
        let action = rows[indexPath.row].2
        switch action {
        case .edit:
            guard let local else { return }
            let editor = DistributionIconController(projectName: projectName, icon: local, repository: linked) {}
            navigationController?.pushViewController(editor, animated: true)
        case .sync:
            presentConfirmation(title: "Sync the repository?", message: "Fast-forward the local workspace to \(linked.fullName), branch \(snapshot.branch), including other updates on that branch.", confirmTitle: "Sync") { [weak self] in self?.run(action) }
        case let .withdraw(item):
            let note = item.path.hasPrefix("images/") ? "同名图标可能由多个包共用。不会删除本地图标或安装包。" : "只撤回这个版本和架构，不会卸载或删除本地构建包。"
            let message = "\(item.repository) · \(item.branch)\n\(item.path)\n\(note)"
            presentConfirmation(title: "Withdraw from the repository?", message: String.LocalizationValue(message), confirmTitle: "Withdraw", destructive: true) { [weak self] in self?.run(action) }
        }
    }
}
