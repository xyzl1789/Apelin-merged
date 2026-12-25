import ApelinCore
import ApelinProtocol
import UIKit

/// The first step of distributing a project. The release packages builds
/// already made of its current version, roothide and rootless, come first
/// (`DistributionPackages`), each Built, Shared or Published: the selected
/// ones are published together in one commit, or as one GitHub Release of
/// the project's repository, and any one is shared from its row, as its
/// build made it, so a version already packaged needs no
/// second build. Below them, pick a target, see what the package should not
/// carry yet, then build on its own page (`DistributionBuildController`).
/// What the check finds is advice: Build still goes ahead after a
/// confirmation. Ask Agent to Prepare hands the work to the
/// project's conversation. What stops the build — an error the check
/// finds, such as a workspace script that is not in the project — is listed
/// and Build waits for it to be fixed. A workspace is built by its own
/// script, whose package is checked once it is written, and its newest
/// release packages are listed whatever their version. A project with no
/// build description or script (`ProjectBuildMethod`) has nothing to
/// package: the page says so and offers no target.
@MainActor
final class ProjectDistributionController: TableController {
    private enum Section: Hashable {
        case project, packages, target, readiness
    }

    private enum Row: Hashable {
        case platform, androidPerformance, androidSigning, configureSigning, environment, apk(BuildConfiguration)
        case project, icon, sourceFiles, obfuscation(BuildConfiguration), package(BuildBootstrap), publish, release, target(BuildBootstrap), configuration(BuildConfiguration), checking, ready, blocker(Int), issue(Int), prepare, unavailable
    }

    private struct RowContent: Equatable {
        var row: Row
        var text: String?
        var secondaryText: String?
        /// What VoiceOver reads for the row when it is not the two texts.
        var spokenText: String?
        var spokenValue: String?
        var selected = false
        var enabled = true
        var iconBytes: Data?
    }

    private var icon: DistributionIconFile?
    private var iconReader: Task<Void, Never>?
    private var iconRepository: DistributionRepository?
    private weak var iconPage: DistributionIconController?
    private let projectName: String
    private var androidKeystoreID: String?
    private var androidKeystores: [AndroidKeystoreSummary] = []
    private var androidPerformanceProfile: AndroidBuildPerformanceProfile = .balanced
    private var isUpdatingPerformanceProfile = false
    private var isUpdatingSigning = false
    private var androidAPKs: [BuildConfiguration: DistributionAPK] = [:]
    private var busy: Bool { isPreparingPackage || isUpdatingSigning || isUpdatingPerformanceProfile }
    private var checkedProjectID: String?
    /// Asks the project's conversation to prepare the package; nil where
    /// the page was not opened from one.
    private let onPrepare: ((String) -> Void)?
    @objc private dynamic var displayName: String?
    private var selectedTargets: Set<BuildBootstrap> = [.roothide]
    /// The configuration an `.ipa` project builds: it has no bootstrap to
    /// choose between, only Debug or Release.
    private var selectedConfiguration: BuildConfiguration = .release
    @objc private dynamic var obfuscationEnabled: [String: Bool] = [:]
    /// Whether the description builds one app as an `.ipa`; read with the
    /// manifest, so the page offers no target for one.
    private var isIPA = false
    /// Nil until the manifest is read; one that cannot build takes the
    /// targets away.
    private var method: ProjectBuildMethod?
    /// The check's errors: the build would stop at them.
    private var blockers: [ProjectDiagnostic] = []
    private var issues: [ProjectDiagnostic] = []
    @objc private dynamic var checking = true
    @objc private dynamic var showsChecking = false
    @objc private dynamic var hasCheckResult = false
    private var loadingDelay: Task<Void, Never>?
    @objc private dynamic var checkFailure: String?
    private var check: Task<Void, Never>?
    /// The release packages builds left, per target, read again each time
    /// the page appears; the ones picked to publish, by artifact.
    private var packages: [BuildBootstrap: DistributionPackage] = [:]
    @objc private dynamic var selectedPackages: Set<String> = []
    private var packageReader: Task<Void, Never>?
    /// While a package is read back to be shared or published.
    @objc private dynamic var isPreparingPackage = false { didSet { updateRows() } }
    @objc private dynamic var hasAppeared = false
    private var dataSource: TableDataSource<Section, Row, RowContent>!

    init(projectName: String, onPrepare: ((String) -> Void)? = nil) {
        self.projectName = projectName
        self.onPrepare = onPrepare
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(projectName:onPrepare:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Distribute Project")
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: String(localized: "Build"),
            primaryAction: UIAction { [weak self] _ in self?.build() },
        )
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Distribution")
        dataSource = TableDataSource(
            tableView: tableView,
            identifier: { $0.row },
        ) { [weak self] tableView, indexPath, content in
            let cell = tableView.dequeueReusableCell(withIdentifier: "Distribution", for: indexPath)
            self?.configure(cell, value: content)
            return cell
        }
        dataSource.allowsEditing = true
        dataSource.headerTitle = { [weak self] section in
            switch section {
            case .project: nil
            case .packages: self?.method == .android ? String(localized: "Built APKs") : String(localized: "Packages")
            case .target: self?.method == .android ? String(localized: "Build Configuration") : String(localized: "Target")
            case .readiness: String(localized: "Before Distributing")
            }
        }
        dataSource.footerTitle = { [weak self] section in
            switch section {
            case .packages:
                self?.method == .android
                    ? String(localized: "Share an .apk or install it on a connected Android device over Wireless ADB without rebuilding.")
                    : String(localized: "Select packages to publish together, or share one from its row. Swipe left to remove a local package.")
            case .target:
                self?.isIPA == true || self?.method == .android
                    ? String(localized: "Choose Debug or Release, then tap “Build”.")
                    : String(localized: "Select one or both targets, then tap “Build”. Each target is built separately.")
            case .readiness:
                self?.blockers.isEmpty == false
                    ? String(localized: "Fix these before building.")
                    : self?.issues.isEmpty == false
                    ? String(localized: "These are suggestions. You can still build the package.")
                    : nil
            case .project: nil
            }
        }
        updateRows()
        refreshCheck()
        Task { [weak self] in
            guard let self else { return }
            displayName = await (try? ProjectSummary.load())?.first { $0.name == self.projectName }?.displayTitle
            updateRows()
        }
    }

    /// A project changed while the build page was open is checked again
    /// on the way back, and its packages are read again each time: a build
    /// or a publish may have changed them.
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if hasAppeared {
            refreshCheck()
        }
        refreshPackages()
        refreshIcon()
        hasAppeared = true
    }

    private func refreshIcon() {
        iconReader?.cancel()
        let name = projectName
        iconReader = Task { [weak self] in
            let found = await DistributionProject.icon(named: name)
            guard let self, !Task.isCancelled else { return }
            icon = found
            updateRows()
        }
    }

    override func tableView(_: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle {
        guard !busy, case .package? = dataSource.itemIdentifier(for: indexPath) else { return .none }
        return .delete
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !busy,
              case let .package(target)? = dataSource.itemIdentifier(for: indexPath),
              let package = packages[target]
        else { return nil }
        let remove = UIContextualAction(style: .destructive, title: String(localized: "Remove")) { [weak self] _, _, completion in
            completion(false)
            self?.removePackage(package.artifactID)
        }
        remove.image = UIImage(systemName: "trash")
        let actions = UISwipeActionsConfiguration(actions: [remove])
        actions.performsFirstActionWithFullSwipe = false
        return actions
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard !busy else { return }
        switch dataSource.itemIdentifier(for: indexPath) {
        case let .apk(configuration):
            if let apk = androidAPKs[configuration] { presentAPKActions(apk, at: indexPath) }
        case .androidSigning, .configureSigning:
            if !checking { presentAndroidSigningPicker(at: indexPath) }
        case .androidPerformance:
            if !checking { presentAndroidPerformancePicker(at: indexPath) }
        case .environment:
            navigationController?.pushViewController(AndroidEnvironmentController(), animated: true)
        case let .package(target):
            guard !isPreparingPackage, let package = packages[target] else { return }
            if selectedPackages.remove(package.artifactID) == nil {
                selectedPackages.insert(package.artifactID)
            }
            updateRows()
        case .publish:
            publish()
        case .release:
            publishRelease()
        case .sourceFiles:
            navigationController?.pushViewController(SourceFilesController(projectName: projectName), animated: true)
        case .icon:
            guard let icon else { return }
            let page = DistributionIconController(projectName: projectName, icon: icon, repository: iconRepository) { [weak self] in
                self?.refreshIcon()
            }
            iconPage = page
            navigationController?.pushViewController(page, animated: true)
        case let .target(target):
            if selectedTargets.remove(target) == nil {
                selectedTargets.insert(target)
            }
            refreshCheck()
        case let .configuration(configuration) where configuration != selectedConfiguration:
            selectedConfiguration = configuration
            if method == .android { refreshCheck() } else { updateRows() }
        case let .obfuscation(configuration):
            navigationController?.pushViewController(
                ProjectObfuscationController(projectName: projectName, configuration: configuration),
                animated: !UIAccessibility.isReduceMotionEnabled,
            )
        case .prepare:
            prepare()
        default:
            break
        }
    }

    // MARK: - Rows

    private func configure(_ cell: UITableViewCell, value: RowContent) {
        var content: UIListContentConfiguration = switch value.row {
        case .project, .platform: .valueCell()
        case .ready, .issue: .explanatoryCell()
        default: .stackedValueCell()
        }
        content.text = value.text
        content.secondaryText = value.secondaryText
        content.secondaryTextProperties.color = .secondaryLabel
        cell.accessoryType = .none
        cell.accessoryView = nil
        cell.selectionStyle = .none
        cell.isAccessibilityElement = true
        cell.accessibilityTraits = .staticText
        cell.accessibilityCustomActions = nil

        func configureChoice(_ glyph: SettingsGlyph) {
            content.leadingGlyph(glyph, tint: .tintColor)
            cell.accessoryType = value.selected ? .checkmark : .none
            cell.selectionStyle = .default
            cell.accessibilityTraits = value.selected ? [.button, .selected] : .button
        }

        switch value.row {
        case .project:
            content.leadingGlyph(.folder, tint: .tintColor)
        case .platform:
            content.leadingGlyph(.buildPlatform, tint: .tintColor)
        case let .apk(configuration):
            content.image = UIImage(systemName: "shippingbox.fill")
            content.imageProperties.tintColor = .systemGreen
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
            cell.accessoryView = shareAPKButton(for: configuration)
            cell.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: String(localized: "Share .apk")) { [weak self, weak cell] _ in
                    guard let self, let cell else { return false }
                    shareAPK(configuration, from: cell)
                    return true
                },
            ]
        case .sourceFiles:
            content.image = UIImage(systemName: "shippingbox")
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        case .icon:
            if let bytes = value.iconBytes { content.image = UIImage(data: bytes, scale: 8) }
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        case let .package(target):
            content.image = UIImage(systemName: value.selected ? "checkmark.circle.fill" : "circle")
            content.imageProperties.tintColor = value.selected ? .tintColor : .tertiaryLabel
            cell.selectionStyle = .default
            cell.accessibilityTraits = value.selected ? [.button, .selected] : .button
            cell.accessoryView = shareButton(for: target)
            // the row is the element, so its Share button is reached as an action
            cell.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: String(localized: "Share Package")) { [weak self, weak cell] _ in
                    guard let self, let cell else { return false }
                    share(target, from: cell)
                    return true
                },
            ]
        case .publish, .release:
            content.textProperties.color = value.enabled ? .tintColor : .tertiaryLabel
            cell.selectionStyle = value.enabled ? .default : .none
            cell.accessibilityTraits = value.enabled ? .button : [.button, .notEnabled]
        case .target(.roothide):
            configureChoice(.roothide)
        case .target(.rootless):
            configureChoice(.rootless)
        case .configuration(.debug):
            configureChoice(.debugBuild)
        case .configuration(.release):
            configureChoice(.releaseBuild)
        case .obfuscation:
            content.image = UIImage(systemName: value.selected ? "lock.shield.fill" : "lock.shield")
            content.imageProperties.tintColor = value.selected ? .tintColor : .tertiaryLabel
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        case .androidPerformance:
            content.image = UIImage(systemName: "speedometer")
            content.imageProperties.tintColor = value.enabled ? .tintColor : .tertiaryLabel
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = value.enabled ? .default : .none
            cell.accessibilityTraits = value.enabled ? .button : [.button, .notEnabled]
        case .androidSigning:
            content.image = UIImage(systemName: value.selected ? "key.fill" : "key")
            content.imageProperties.tintColor = value.selected ? .systemGreen : .systemOrange
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        case .configureSigning, .environment:
            content.textProperties.color = .tintColor
            content.image = UIImage(systemName: value.row == .environment ? "gearshape" : "key")
            content.imageProperties.tintColor = .tintColor
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        case .checking:
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            cell.accessoryView = spinner
        case .ready:
            content.image = UIImage(systemName: "checkmark.seal.fill")
            content.imageProperties.tintColor = .systemGreen
        case .blocker:
            content.image = UIImage(systemName: "xmark.octagon.fill")
            content.imageProperties.tintColor = .systemRed
            content.textProperties.numberOfLines = 0
        case .issue:
            content.image = UIImage(systemName: "exclamationmark.triangle.fill")
            content.imageProperties.tintColor = .systemOrange
            content.textProperties.numberOfLines = 0
            content.secondaryTextProperties.numberOfLines = 0
        case .prepare:
            content.leadingGlyph(.prepareWithAgent, tint: .tintColor)
            content.textProperties.color = .tintColor
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        case .unavailable:
            content.textProperties.numberOfLines = 0
            content.textProperties.color = .secondaryLabel
        }
        cell.contentConfiguration = content
        cell.accessibilityLabel = value.spokenText
            ?? [value.text, value.secondaryText].compactMap(\.self).joined(separator: ", ")
        cell.accessibilityValue = value.spokenValue
    }

    private func shareAPKButton(for configuration: BuildConfiguration) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "square.and.arrow.up"), for: .normal)
        button.accessibilityLabel = String(localized: "Share .apk")
        button.sizeToFit()
        button.addAction(UIAction { [weak self, weak button] _ in
            guard let self, let button else { return }
            shareAPK(configuration, from: button)
        }, for: .touchUpInside)
        return button
    }

    /// The Share button at a package row's trailing edge.
    private func shareButton(for target: BuildBootstrap) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "square.and.arrow.up"), for: .normal)
        button.accessibilityLabel = String(localized: "Share Package")
        button.sizeToFit()
        button.addAction(UIAction { [weak self, weak button] _ in
            guard let self, let button else { return }
            share(target, from: button)
        }, for: .touchUpInside)
        return button
    }

    @objc private dynamic func updateRows() {
        let canBuild = method?.canBuild ?? true
        var readiness: [RowContent]
        if let blocker = method?.blocker {
            readiness = [RowContent(row: .unavailable, text: blocker)]
        } else if showsChecking {
            readiness = [RowContent(row: .checking, text: String(localized: "Checking…"))]
        } else if !hasCheckResult {
            readiness = []
        } else if let checkFailure {
            readiness = [RowContent(row: .unavailable, text: checkFailure)]
        } else if blockers.isEmpty, issues.isEmpty {
            readiness = [RowContent(
                row: .ready,
                text: String(localized: "Ready to distribute"),
                secondaryText: method == .script
                    ? String(localized: "The package is checked after the build script writes it.")
                    : nil,
            )]
        } else {
            readiness = blockers.indices.map { index in
                RowContent(row: .blocker(index), text: blockers[index].message)
            }
            if method == .android, blockers.contains(where: { $0.code.hasPrefix("android.signing.") }) {
                readiness.append(RowContent(row: .configureSigning, text: String(localized: "Select or Create Release Keystore…")))
            }
            readiness += issues.indices.map { index in
                RowContent(
                    row: .issue(index),
                    text: DistributionAdvice.title(of: issues[index]),
                    secondaryText: DistributionAdvice.advice(for: issues[index]),
                )
            }
            if onPrepare != nil {
                readiness.append(RowContent(row: .prepare, text: String(localized: "Ask Agent to Prepare")))
            }
        }
        var projectRows = [RowContent(row: .project, text: String(localized: "Project"), secondaryText: displayName ?? projectName)]
        if method == .android {
            projectRows.append(RowContent(row: .platform, text: String(localized: "Platform"), secondaryText: "Android (.apk)"))
            projectRows.append(RowContent(row: .androidPerformance, text: String(localized: "Build Performance"),
                                          secondaryText: Self.performanceTitle(for: androidPerformanceProfile), enabled: !busy && !checking))
            if selectedConfiguration == .release {
                let signingOK = hasCheckResult && !checking && checkFailure == nil && !blockers.contains {
                    $0.code.hasPrefix("android.signing.") || $0.code == "android.runtime.missing"
                }
                let value = androidKeystoreID ?? (signingOK ? String(localized: "Project Gradle Config") : String(localized: "Not Configured"))
                projectRows.append(RowContent(row: .androidSigning, text: String(localized: "Signing Keystore"),
                                              secondaryText: value, selected: signingOK))
            }
            projectRows.append(RowContent(row: .environment, text: String(localized: "Android Environment Settings…")))
        }
        if method == .description {
            let configuration: BuildConfiguration = isIPA ? selectedConfiguration : .release
            let enabled = obfuscationEnabled[configuration.rawValue] == true
            projectRows.append(RowContent(
                row: .obfuscation(configuration), text: "代码保护", secondaryText: enabled ? "已启用代码保护" : "未启用",
                spokenText: "代码保护", spokenValue: enabled ? "已启用代码保护" : "未启用", selected: enabled,
            ))
        }
        if method != .android, !isIPA, iconRepository != nil {
            projectRows.append(RowContent(row: .sourceFiles, text: "管理软件源", secondaryText: iconRepository?.fullName))
        }
        if let icon, method != .android, !isIPA {
            projectRows.append(RowContent(row: .icon, text: String(localized: "Image"), secondaryText: icon.localPath, iconBytes: icon.png))
        }
        var sections: [(Section, [RowContent])] = [(.project, projectRows)]
        if method == .android {
            let rows = [BuildConfiguration.release, .debug].compactMap { androidAPKs[$0] }.map { apk in
                let title = apk.configuration == .release ? String(localized: "Release APK") : String(localized: "Debug APK")
                let size = ByteCountFormatter.string(fromByteCount: apk.byteCount, countStyle: .file)
                return RowContent(row: .apk(apk.configuration), text: title, secondaryText: "\(apk.version) · \(size) · \(apk.state.title)")
            }
            if !rows.isEmpty { sections.append((.packages, rows)) }
        }
        let listed = method == .android || isIPA ? [] : BuildBootstrap.allCases.compactMap { packages[$0] }
        if !listed.isEmpty {
            let rows = listed.map { package in
                let state = package.state.title
                return RowContent(
                    row: .package(package.bootstrap),
                    text: package.bootstrap.rawValue,
                    secondaryText: String(localized: "\(package.version), \(state)"),
                    spokenText: "\(package.bootstrap.rawValue), \(package.version)",
                    spokenValue: state,
                    selected: selectedPackages.contains(package.artifactID),
                )
            }
            let canPublish = !isPreparingPackage && listed.contains { selectedPackages.contains($0.artifactID) }
            let publish = RowContent(row: .publish, text: String(localized: "Publish to Repository"), enabled: canPublish)
            let release = RowContent(row: .release, text: String(localized: "Publish to GitHub Release"), enabled: canPublish)
            sections.append((.packages, rows + [publish, release]))
        }
        if canBuild {
            sections.append((.target, isIPA || method == .android
                ? [BuildConfiguration.debug, .release].map { configuration in
                    RowContent(
                        row: .configuration(configuration),
                        text: configuration == .debug ? String(localized: "Debug") : String(localized: "Release"),
                        selected: configuration == selectedConfiguration,
                    )
                }
                : BuildBootstrap.allCases.map { target in
                    RowContent(row: .target(target), text: target.rawValue, selected: selectedTargets.contains(target))
                }))
        }
        if !readiness.isEmpty {
            sections.append((.readiness, readiness))
        }
        dataSource.update(sections, reconfigure: true)
        navigationItem.rightBarButtonItem?.isEnabled = canBuild && !busy && blockers.isEmpty && !checking
            && checkFailure == nil && (isIPA || method == .android || !selectedTargets.isEmpty)
    }

    // MARK: - The check

    /// The distribution check for the chosen target (any, before one is
    /// chosen); a newer one replaces a check still running.
    @objc private dynamic func refreshCheck() {
        check?.cancel()
        loadingDelay?.cancel()
        checking = true
        showsChecking = false
        updateRows()
        loadingDelay = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            guard let self, !Task.isCancelled, checking else { return }
            showsChecking = true
            updateRows()
        }
        let target = selectedTargets.count == 1 ? selectedTargets.first : nil
        check = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    loadingDelay?.cancel()
                    checking = false
                    showsChecking = false
                    hasCheckResult = true
                    updateRows()
                }
            }
            do {
                let project = try await DistributionProject.resolve(named: projectName)
                guard !Task.isCancelled else { return }
                checkedProjectID = project.id
                method = project.method
                isIPA = project.isIPA
                obfuscationEnabled = project.obfuscationMembers.mapValues { $0.values.contains(true) }
                if project.method == .android {
                    androidKeystoreID = project.androidKeystoreID
                    let keystores = try? await ApelinService.app.androidKeystoreList()
                    guard !Task.isCancelled else { return }
                    let status = try? await ApelinService.app.androidStatus()
                    guard !Task.isCancelled else { return }
                    androidKeystores = keystores?.keystores.filter { $0.managed && AndroidSigningSecret.isValidID($0.id) } ?? []
                    androidPerformanceProfile = status?.buildPerformanceProfile ?? .balanced
                }
                guard project.method.canBuild else {
                    blockers = []
                    issues = []
                    checkFailure = nil
                    return
                }
                let response = try await ApelinService.app.projectCheck(
                    projectID: project.id,
                    purpose: project.method == .android && selectedConfiguration == .debug ? nil : .distribution,
                    bootstrap: target,
                )
                guard !Task.isCancelled else { return }
                checkFailure = nil
                blockers = response.diagnostics.filter { $0.severity == .error }
                issues = response.diagnostics.filter { $0.code.hasPrefix("distribution.") && $0.severity != .error }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                blockers = []
                issues = []
                checkFailure = error.readableMessage
            }
        }
    }

    // MARK: - Packages

    /// The release packages of the version the manifest names now, and
    /// whether the linked repository holds each.
    @objc private dynamic func refreshPackages() {
        packageReader?.cancel()
        dataSource.beginLoad()
        packageReader = Task { [weak self] in
            guard let self else { return }
            var found: [BuildBootstrap: DistributionPackage] = [:]
            if let project = try? await DistributionProject.resolve(named: projectName), project.method.canBuild {
                isIPA = project.isIPA
                obfuscationEnabled = project.obfuscationMembers.mapValues { $0.values.contains(true) }
                guard !Task.isCancelled else { return }
                if project.method == .android {
                    let apks = await DistributionPackages.newestAPKs(projectID: project.id)
                    guard !Task.isCancelled else { return }
                    androidAPKs = apks
                    show([:])
                    return
                }
                androidAPKs = [:]
                // the link needs no network; a failure leaves every package unpublished
                let linked = try? await ApelinService.app.distributionRepositoryList(repositories: false).linked
                guard !Task.isCancelled else { return }
                iconRepository = linked
                iconPage?.updateRepository(linked)
                found = await DistributionPackages.newest(
                    projectID: project.id,
                    package: project.package,
                    isWorkspace: project.method == .script,
                    repository: linked,
                )
            }
            guard !Task.isCancelled else { return }
            show(found)
        }
    }

    /// A package seen for the first time is picked unless it is published
    /// already; one seen before keeps the reader's choice until it becomes
    /// published.
    private func show(_ found: [BuildBootstrap: DistributionPackage]) {
        let before = Dictionary(packages.values.map { ($0.artifactID, $0) }) { first, _ in first }
        selectedPackages = Set(found.values.filter { package in
            guard let earlier = before[package.artifactID] else { return !package.isPublished }
            return selectedPackages.contains(package.artifactID) && (earlier.isPublished || !package.isPublished)
        }.map(\.artifactID))
        packages = found
        updateRows()
    }

    private func removePackage(_ artifactID: String) {
        guard !isPreparingPackage,
              presentedViewController == nil,
              let package = packages.values.first(where: { $0.artifactID == artifactID })
        else { return }
        packageReader?.cancel()
        isPreparingPackage = true
        updateRows()
        Task { [self] in
            do {
                try await DistributionPackages.remove(package)
                packages[package.bootstrap] = nil
                selectedPackages.remove(artifactID)
            } catch {
                presentNotice(title: "Unable to Remove", message: error.readableMessage)
            }
            isPreparingPackage = false
            updateRows()
            refreshPackages()
            refreshIcon()
        }
    }

    private func share(_ target: BuildBootstrap, from anchor: UIView) {
        guard let package = packages[target], !isPreparingPackage, presentedViewController == nil else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.share(package.item, from: self, anchor: anchor) { [weak self] in
                self?.updateRows()
            }
            isPreparingPackage = false
        }
    }

    /// The selected packages, roothide's first, in one publish.
    @objc private dynamic func publish() {
        let chosen = BuildBootstrap.allCases.compactMap { packages[$0] }.filter { selectedPackages.contains($0.artifactID) }
        guard !chosen.isEmpty, !isPreparingPackage else { return }
        isPreparingPackage = true
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.publish(chosen.map(\.item), from: self)
            isPreparingPackage = false
            updateRows()
        }
    }

    /// The selected packages, roothide's first, as one GitHub Release.
    @objc private dynamic func publishRelease() {
        let chosen = BuildBootstrap.allCases.compactMap { packages[$0] }.filter { selectedPackages.contains($0.artifactID) }
        guard !chosen.isEmpty, !isPreparingPackage else { return }
        isPreparingPackage = true
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.release(chosen.map(\.item), projectName: projectName, from: self)
            isPreparingPackage = false
            updateRows()
        }
    }

    // MARK: - Actions

    @objc private dynamic func build() {
        guard !checking, !busy, checkFailure == nil, let method, method.canBuild,
              let projectID = checkedProjectID, blockers.isEmpty else { return }
        let archive = isIPA || method == .android
        let targets: [BuildBootstrap] = archive ? [.roothide] : BuildBootstrap.allCases.filter(selectedTargets.contains)
        guard !targets.isEmpty else { return }
        let page = DistributionBuildController(
            projectName: projectName, projectID: projectID, targets: targets, method: method,
            configuration: archive ? selectedConfiguration : .release, isIPA: isIPA && method != .android,
        )
        let open: () -> Void = { [weak self] in
            self?.navigationController?.pushViewController(page, animated: true)
        }
        guard !issues.isEmpty else {
            open()
            return
        }
        presentConfirmation(
            title: "Build Anyway?",
            message: "Some details still need attention before other people install this package.",
            confirmTitle: "Build",
            onConfirm: open,
        )
    }

    @objc private dynamic func prepare() {
        guard !checking, let onPrepare else { return }
        let destinations = BuildBootstrap.allCases.filter(selectedTargets.contains).map(\.rawValue).joined(separator: ", ")
        let prompt = if method == .android {
            String(localized: "Prepare this Android project for distribution: check apelin_project_check_distribution, fix any Gradle or signing issues reported by project check, then tell me what you changed. Do not build yet.")
        } else if method == .script {
            String(localized: "Prepare this workspace for distribution: run apelin_project_check_distribution and fix everything it lists, and make sure its build script writes a release package for each target when APELIN_CONFIGURATION is release, with the package’s real name, identifier, author and a new version. Then tell me what you changed. Do not build yet.")
        } else if !destinations.isEmpty, !isIPA {
            String(localized: "Prepare this project for distribution to \(destinations): run apelin_project_check_distribution, fix everything it lists (the package’s name, description, author and version, its identifiers, and the app’s icon if it has one), then tell me what you changed. Do not build yet.")
        } else {
            String(localized: "Prepare this project for distribution: run apelin_project_check_distribution, fix everything it lists (the package’s name, description, author and version, its identifiers, and the app’s icon if it has one), then tell me what you changed. Do not build yet.")
        }
        dismiss(animated: true) { onPrepare(prompt) }
    }

    private func shareAPK(_ configuration: BuildConfiguration, from anchor: UIView) {
        guard let apk = androidAPKs[configuration], !isPreparingPackage, presentedViewController == nil else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.share(apk.item, from: self, anchor: anchor) { [weak self] in
                self?.updateRows()
            }
            isPreparingPackage = false
        }
    }

    private func presentAPKActions(_ apk: DistributionAPK, at indexPath: IndexPath) {
        let title = apk.configuration == .release
            ? String(localized: "Release APK")
            : String(localized: "Debug APK")
        let sizeText = ByteCountFormatter.string(fromByteCount: apk.byteCount, countStyle: .file)
        let sheet = UIAlertController(
            title: title,
            message: "\(apk.file.lastPathComponent)\n\(apk.packageID) · \(apk.version) · \(sizeText)",
            preferredStyle: .actionSheet,
        )
        sheet.addAction(UIAlertAction(title: String(localized: "Share .apk"), style: .default) { [weak self] _ in
            guard let self, androidAPKs[apk.configuration]?.artifactID == apk.artifactID, let cell = tableView.cellForRow(at: indexPath) else { return }
            shareAPK(apk.configuration, from: cell)
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Install via Wireless ADB"), style: .default) { [weak self] _ in
            guard let self, !busy, androidAPKs[apk.configuration]?.artifactID == apk.artifactID else { return }
            AndroidDistribution.install(artifactID: apk.artifactID, digest: apk.digest, from: self) { [weak self] active in
                self?.isPreparingPackage = active
            }
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        if let pop = sheet.popoverPresentationController, let cell = tableView.cellForRow(at: indexPath) {
            pop.sourceView = cell
            pop.sourceRect = cell.bounds
        }
        present(sheet, animated: true)
    }

    private static func performanceTitle(for profile: AndroidBuildPerformanceProfile) -> String {
        switch profile {
        case .conservative: String(localized: "Conservative")
        case .balanced: String(localized: "Balanced")
        case .fast: String(localized: "Fast")
        }
    }

    private func presentAndroidPerformancePicker(at indexPath: IndexPath) {
        let current = androidPerformanceProfile
        let sheet = UIAlertController(
            title: String(localized: "Build Performance"),
            message: String(localized: "Balances Gradle/R8 speed against iOS stability. Release builds with R8 automatically reserve an extra CPU core and limit parallel workers."),
            preferredStyle: .actionSheet,
        )
        let choices: [(AndroidBuildPerformanceProfile, String)] = [
            (.balanced, String(localized: "Balanced (Recommended)")),
            (.conservative, String(localized: "Conservative (Lowest Heat & RAM)")),
            (.fast, String(localized: "Fast (Higher CPU & RAM)")),
        ]
        for (profile, label) in choices {
            let title = profile == current ? "\(label) ✓" : label
            sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                self?.saveAndroidPerformanceProfile(profile)
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        if let pop = sheet.popoverPresentationController, let cell = tableView.cellForRow(at: indexPath) {
            pop.sourceView = cell
            pop.sourceRect = cell.bounds
        }
        present(sheet, animated: true)
    }

    private func saveAndroidPerformanceProfile(_ profile: AndroidBuildPerformanceProfile) {
        guard profile != androidPerformanceProfile, !isUpdatingPerformanceProfile else { return }
        isUpdatingPerformanceProfile = true
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            do {
                let updated = try await ApelinService.app.androidSetDefaults(buildPerformanceProfile: profile)
                androidPerformanceProfile = updated.buildPerformanceProfile ?? profile
                isUpdatingPerformanceProfile = false
                updateRows()
            } catch {
                isUpdatingPerformanceProfile = false
                updateRows()
                presentNotice(title: "Unable to Update Setting", message: error.readableMessage)
            }
        }
    }

    // MARK: - Android Release Signing

    private func presentAndroidSigningPicker(at indexPath: IndexPath) {
        let sheet = UIAlertController(
            title: String(localized: "Release Signing Keystore"),
            message: androidKeystores.isEmpty
                ? String(localized: "No Release Keystore exists yet. Create one now to sign Release APKs.")
                : String(localized: "Choose a managed keystore for Release APK builds, or create a new one."),
            preferredStyle: .actionSheet,
        )
        for ks in androidKeystores {
            let selectedMark = ks.id == androidKeystoreID ? " ✓" : ""
            sheet.addAction(UIAlertAction(title: "\(ks.id) (\(ks.alias))\(selectedMark)", style: .default) { [weak self] _ in
                self?.bindAndroidKeystoreID(ks.id)
            })
        }
        if androidKeystoreID != nil {
            sheet.addAction(UIAlertAction(title: String(localized: "Use Project Gradle Signing"), style: .default) { [weak self] _ in
                self?.bindAndroidKeystoreID(nil)
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Create Release Keystore…"), style: .default) { [weak self] _ in
            self?.promptCreateAndroidKeystore()
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Android Environment Settings…"), style: .default) { [weak self] _ in
            self?.navigationController?.pushViewController(AndroidEnvironmentController(), animated: true)
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        if let pop = sheet.popoverPresentationController, let cell = tableView.cellForRow(at: indexPath) {
            pop.sourceView = cell
            pop.sourceRect = cell.bounds
        }
        present(sheet, animated: true)
    }

    private func promptCreateAndroidKeystore() {
        let alert = UIAlertController(
            title: String(localized: "Create Release Keystore"),
            message: String(localized: "Generates a local RSA-2048 keystore stored privately under Android/keystores/ and selects it for this project."),
            preferredStyle: .alert,
        )
        alert.addTextField { $0.placeholder = "release" }
        alert.addTextField {
            $0.placeholder = String(localized: "Password (at least 6 characters)")
            $0.isSecureTextEntry = true
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Create"), style: .default) { [weak self, weak alert] _ in
            guard let self, let alert, !busy else { return }
            let rawID = alert.textFields?[0].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let id = rawID.isEmpty ? "release" : rawID
            let pass = alert.textFields?[1].text ?? ""
            guard pass.count >= 6 else {
                self.presentNotice(
                    title: "Invalid Password",
                    message: "Keystore password must be at least 6 characters.",
                )
                return
            }
            isUpdatingSigning = true
            updateRows()
            Task { [weak self] in
                guard let self else { return }
                do {
                    let created = try await ApelinService.app.androidKeystoreCreate(
                        id: id,
                        storePassword: pass,
                        keyPassword: pass,
                    )
                    self.isUpdatingSigning = false
                    self.bindAndroidKeystoreID(created.id)
                } catch {
                    self.isUpdatingSigning = false
                    self.updateRows()
                    self.presentNotice(title: "Keystore Error", message: error.readableMessage)
                }
            }
        })
        present(alert, animated: true)
    }

    private func bindAndroidKeystoreID(_ id: String?) {
        guard !busy, method == .android, let projectID = checkedProjectID else { return }
        isUpdatingSigning = true
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            defer {
                isUpdatingSigning = false
                refreshCheck()
            }
            do {
                try await DistributionProject.setAndroidKeystoreID(id, forProjectNamed: projectName, projectID: projectID, previous: androidKeystoreID)
            } catch {
                presentNotice(title: "Unable to Update Project", message: error.readableMessage)
            }
        }
    }
}

/// The project folder's identity, read from its own manifest after the
/// folder is resolved inside `Projects/`.
enum DistributionProject {
    /// The project's ID; throws for one with nothing to build its package
    /// from, saying what it needs.
    static func id(named name: String) async throws -> String {
        let project = try await resolve(named: name)
        if let blocker = project.method.blocker {
            throw ApelinError(.badRequest, blocker)
        }
        return project.id
    }

    static func sourcePackageID(named name: String) async -> String? {
        guard let project = try? await resolve(named: name), !project.isIPA else { return nil }
        let packageID: String?
        switch project.method {
        case .description: packageID = project.package?.id
        case .script: packageID = await DistributionPackages.uniqueReleasePackageID(projectID: project.id)
        default: return nil
        }
        return packageID
    }

    static func icon(named name: String) async -> DistributionIconFile? {
        guard let packageID = await sourcePackageID(named: name), !Task.isCancelled else { return nil }
        return await Task.detached { DistributionIconFile.read(projectName: name, packageID: packageID) }.value
    }

    /// What the distribution pages read from a project's manifest.
    struct Manifest {
        var id: String
        /// How its package is built.
        var method: ProjectBuildMethod
        /// The package its description builds, and the version; nil for a
        /// workspace, whose script decides both, and a description that
        /// names neither.
        var package: (id: String, version: String)?
        /// Whether the description packages one app as an `.ipa`, which is
        /// built for a configuration rather than for a bootstrap.
        var isIPA: Bool
        var obfuscationMembers: [String: [String: Bool]]
        var reflectionLevels: [String: String]
        var androidKeystoreID: String?
    }

    static func resolve(named name: String) async throws -> Manifest {
        try await Task.detached { () throws -> Manifest in
            guard let root = DataFolder.app.project(named: name), let canonical = CanonicalPath.resolve(root.path),
                  let projects = CanonicalPath.resolve(DataFolder.app.projects.path),
                  canonical == projects + "/" + name,
                  let manifest = CanonicalPath.resolve(root.appendingPathComponent("apelin-project.json").path),
                  manifest == canonical + "/apelin-project.json"
            else {
                throw ApelinError(.notFound, String(localized: "This project is no longer available."))
            }
            let value = try JSONCoding.decode(JSONValue.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
            guard let id = value["projectID"]?.stringValue else {
                throw ApelinError(.notFound, String(localized: "This project is no longer available."))
            }
            let method = ProjectSummary.isAndroidProject(root: root, manifest: value) ? .android : ProjectBuildMethod(manifest: value)
            var package: (id: String, version: String)?
            if method == .description, let packageID = value["package"]?["id"]?.stringValue,
               let version = value["package"]?["version"]?.stringValue
            {
                package = (packageID, version)
            }
            var obfuscationMembers: [String: [String: Bool]] = [:]
            var reflectionLevels: [String: String] = [:]
            for (name, configuration): (String, BuildConfiguration) in [("Debug", .debug), ("Release", .release)] {
                guard case let .object(members)? = value["configurations"]?[name]?["obfuscation"] else { continue }
                var options: [String: Bool] = [:]
                for key in ["deadStrip", "stripAll", "hideInlines", "autoObjCRename", "stringEncryption", "bogusControlFlow", "instructionSubstitution", "cxxObfusheader"] {
                    options[key] = members[key]?.boolValue == true
                }
                let reflection = members["swiftReflection"]?.stringValue ?? "full"
                options["swiftReflection"] = reflection != "full"
                reflectionLevels[configuration.rawValue] = reflection
                obfuscationMembers[configuration.rawValue] = options
            }
            return Manifest(
                id: id,
                method: method,
                package: package,
                // the description's own format; absent means a .deb
                isIPA: value["package"]?["format"]?.stringValue == BuildArtifact.ipaFormat,
                obfuscationMembers: obfuscationMembers,
                reflectionLevels: reflectionLevels,
                androidKeystoreID: value["android"]?["keystoreID"]?.stringValue,
            )
        }.value
    }

    /// 仅写项目选择。密码经环境服务进入钥匙串，分发页不读写密码文件。
    static func setAndroidKeystoreID(_ id: String?, forProjectNamed name: String, projectID: String, previous: String?) async throws {
        try await Task.detached { () throws in
            guard let root = DataFolder.app.project(named: name), let canonical = CanonicalPath.resolve(root.path),
                  let projects = CanonicalPath.resolve(DataFolder.app.projects.path), canonical == projects + "/" + name,
                  let path = CanonicalPath.resolve(root.appendingPathComponent("apelin-project.json").path),
                  path == canonical + "/apelin-project.json", id.map(AndroidSigningSecret.isValidID) ?? true
            else { throw ApelinError(.notFound, String(localized: "This project is no longer available.")) }
            let url = URL(fileURLWithPath: path)
            let original = try Data(contentsOf: url)
            let manifest = try JSONCoding.decode(JSONValue.self, from: original)
            guard manifest["projectID"]?.stringValue == projectID, ProjectSummary.isAndroidProject(root: root, manifest: manifest),
                  manifest["android"]?["keystoreID"]?.stringValue == previous,
                  var document = try JSONSerialization.jsonObject(with: original) as? [String: Any],
                  document["android"] == nil || document["android"] is [String: Any]
            else { throw ApelinError(.conflict, String(localized: "Invalid project manifest.")) }
            var android = document["android"] as? [String: Any] ?? [:]
            if let id { android["keystoreID"] = id } else { android.removeValue(forKey: "keystoreID") }
            if android.isEmpty { document.removeValue(forKey: "android") } else { document["android"] = android }
            let data = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            guard try Data(contentsOf: url) == original, CanonicalPath.resolve(path) == path else {
                throw ApelinError(.conflict, String(localized: "Invalid project manifest."))
            }
            try data.write(to: url, options: .atomic)
        }.value
    }
}
