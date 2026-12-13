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
            content.secondaryText = icon.localPath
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
            enabled = available && !busy && repository != nil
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
                _ = try await checkedIcon()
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
        guard let repository, !busy else { return }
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
