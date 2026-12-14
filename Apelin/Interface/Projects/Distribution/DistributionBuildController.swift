import ApelinCore
import ApelinProtocol
import Then
import UIKit

/// Builds the selected targets in order, with separate progress and results.
/// Retry keeps successful packages and runs only the unfinished targets.
/// Sharing takes one artifact; publishing can take both without rebuilding.
@MainActor
final class DistributionBuildController: TableController {
    private enum Stage: Int {
        case preparing, compiling, running, packaging, verifying, readyToDistribute

        /// apelin-build's own stages, or a workspace's script's
        /// (`ExternalBuild`: `script`, then `verify`).
        static func stages(for method: ProjectBuildMethod) -> [Stage] {
            method == .script ? [.preparing, .running, .verifying, .readyToDistribute] : [.preparing, .compiling, .packaging, .verifying, .readyToDistribute]
        }

        var title: String {
            switch self {
            case .preparing: String(localized: "Preparing")
            case .compiling: String(localized: "Compiling")
            case .running: String(localized: "Running Build Script")
            case .packaging: String(localized: "Packaging")
            case .verifying: String(localized: "Verifying Package")
            case .readyToDistribute: String(localized: "Ready to Distribute")
            }
        }

        init(event: String, method: ProjectBuildMethod) {
            switch event {
            case "check": self = .preparing
            case "script" where method == .script: self = .running
            case "package": self = .packaging
            case "verify": self = .verifying
            default: self = .compiling
            }
        }
    }

    private enum Section: Hashable {
        case summary(BuildBootstrap), progress(BuildBootstrap), outcome(BuildBootstrap), resources
    }

    private enum Row: Hashable {
        case summary(BuildBootstrap), stage(BuildBootstrap, Stage), log(BuildBootstrap, Stage), outcome(BuildBootstrap), finding(BuildBootstrap, Int), install, resources
    }

    private struct Result {
        let attempt = UUID()
        var clock = BuildWorkflowClock(first: Stage.preparing, fallback: Date())
        var logs: [Stage: BuildWorkflowLog] = [:]
        var state: TaskState?
        var message: String?
        var artifact: BuildArtifact?
        var findings: [ProjectDiagnostic] = []
    }

    private struct RowContent: Equatable {
        var row: Row
        var text: String?
        var secondaryText: String?
        var trailing: String? = nil
        var symbol: String? = nil
        var expanded: Bool? = nil
    }

    private let projectName: String
    private let projectID: String
    private let configuration: BuildConfiguration
    private let isIPA: Bool
    private let queue: BuildWorkflowTargets
    private var isAppArchive: Bool { isIPA || method == .android }
    @objc private dynamic var installStatus: String?
    private var installWork: Task<Void, Never>?
    private var artifact: BuildArtifact? { targets.first.flatMap { results[$0]?.artifact } }
    @objc private dynamic weak var logPage: TaskLogController?
    private let targets: [BuildBootstrap]
    private let method: ProjectBuildMethod
    private var results: [BuildBootstrap: Result] = [:]
    private var work: Task<Void, Never>?
    private var expandedStep: Row?
    private var pendingReveal: Row?
    private var ticker: Task<Void, Never>?
    private var logRefresh: Task<Void, Never>?
    /// The page's resource gauge, below the targets.
    private lazy var resourceCell = BuildResourceCell(style: .default, reuseIdentifier: nil)
    private var resourceMonitor = BuildResourceSampler()
    private var resourceTimer: Timer?
    /// Every line the build logged, for Share Full Log.
    private var logLines: [String] = []
    private var dataSource: TableDataSource<Section, Row, RowContent>!
    /// While the package is read back for Share Package or Publish to
    /// Repository: neither starts again until it is done.
    @objc private dynamic var isPreparingPackage = false {
        didSet { distributeButton.isEnabled = !isPreparingPackage }
    }

    /// The menus read the page as they open, so neither is rebuilt when the
    /// build ends or a package is being read back.
    @objc private dynamic lazy var distributeButton: UIBarButtonItem = .init(
        title: String(localized: "Distribute"),
        menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else { completion([]); return }
            completion(distributionActions(anchor: distributeButton))
        }]),
    ).then {
        // iOS 26's prominent style (the same value), a bold title before it
        $0.style = .done
    }

    @objc private dynamic lazy var moreButton = UIBarButtonItem(
        image: UIImage(systemName: "ellipsis"),
        menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.moreMenuElements() ?? [])
        }]),
    ).then { $0.accessibilityLabel = String(localized: "More") }

    /// Distribute's choices once there is a package, then the log.
    @objc private dynamic func moreMenuElements() -> [UIMenuElement] {
        var elements: [UIMenuElement] = []
        if !items.isEmpty, work == nil {
            elements.append(UIMenu(options: .displayInline, children: distributionActions(anchor: moreButton)))
        }
        elements.append(UIAction(title: String(localized: "Build Log"), image: UIImage(systemName: "doc.plaintext")) { [weak self] _ in
            self?.openLog()
        })
        elements.append(UIAction(
            title: String(localized: "Share Full Log"),
            image: UIImage(systemName: "square.and.arrow.up"),
            attributes: logLines.isEmpty ? .disabled : [],
        ) { [weak self] _ in self?.shareLog() })
        return elements
    }

    /// `anchor`, the item whose menu they were chosen from.
    @objc private dynamic func distributionActions(anchor: UIBarButtonItem) -> [UIMenuElement] {
        let attributes: UIMenuElement.Attributes = isPreparingPackage ? .disabled : []
        let packages = items
        let shareTitle: String
        if isIPA { shareTitle = String(localized: "Share .ipa") }
        else if method == .android { shareTitle = String(localized: "Share .apk") }
        else { shareTitle = String(localized: "Share Package") }
        let shares = packages.map { item in
            UIKit.UIAction(
                title: packages.count > 1 ? item.title : shareTitle,
                image: UIImage(systemName: "square.and.arrow.up"),
                attributes: attributes,
            ) { [weak self, weak anchor] _ in
                guard let anchor else { return }
                self?.sharePackage(item, from: anchor)
            }
        }
        let shareActions: [UIMenuElement] = packages.count > 1
            ? [UIMenu(title: String(localized: "Share Package"), image: UIImage(systemName: "square.and.arrow.up"), children: shares)]
            : shares
        if isIPA { return shareActions }
        if method == .android {
            let install = UIAction(title: String(localized: "Install via Wireless ADB"), image: UIImage(systemName: "wifi"), attributes: attributes) { [weak self] _ in
                guard let self, let artifact, artifact.isAPK, !isPreparingPackage else { return }
                AndroidDistribution.install(artifactID: artifact.artifactID, digest: artifact.digest, from: self) { [weak self] busy in
                    self?.isPreparingPackage = busy
                }
            }
            return shareActions + [install]
        }
        return shareActions + [
            UIAction(
                title: String(localized: "Publish to Repository"),
                image: UIImage(systemName: "shippingbox"),
                attributes: attributes,
            ) { [weak self] _ in
                self?.publish()
            },
            UIAction(
                title: String(localized: "Publish to GitHub Release"),
                image: UIImage(systemName: "tag"),
                attributes: attributes,
            ) { [weak self] _ in
                self?.publishRelease()
            },
        ]
    }

    init(
        projectName: String,
        projectID: String,
        targets: [BuildBootstrap],
        method: ProjectBuildMethod,
        configuration: BuildConfiguration,
        isIPA: Bool,
    ) {
        self.projectName = projectName
        self.projectID = projectID
        let queue = BuildWorkflowTargets(targets.map(\.rawValue))
        self.queue = queue
        self.targets = queue.pending.compactMap(BuildBootstrap.init(rawValue:))
        self.configuration = configuration
        self.isIPA = isIPA
        self.method = method
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(projectName:projectID:targets:method:)")
    }

    private var configurationTitle: String {
        configuration == .debug ? String(localized: "Debug") : String(localized: "Release")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = isAppArchive ? configurationTitle : String(localized: "Distribution Build")
        navigationItem.largeTitleDisplayMode = .never
        tableView.rowHeight = UITableView.automaticDimension
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Build")
        tableView.register(BuildWorkflowStepCell.self, forCellReuseIdentifier: BuildWorkflowStepCell.reuseID)
        tableView.register(BuildWorkflowLogCell.self, forCellReuseIdentifier: BuildWorkflowLogCell.reuseID)
        dataSource = TableDataSource(
            tableView: tableView,
            identifier: { $0.row },
        ) { [weak self] tableView, indexPath, content in
            if case .stage = content.row {
                let cell = tableView.dequeueReusableCell(withIdentifier: BuildWorkflowStepCell.reuseID, for: indexPath)
                (cell as? BuildWorkflowStepCell)?.show(
                    title: content.text ?? "",
                    status: content.secondaryText,
                    time: content.trailing,
                    symbol: content.symbol,
                    expanded: content.expanded == true,
                )
                return cell
            }
            if case let .log(target, step) = content.row {
                let cell = tableView.dequeueReusableCell(withIdentifier: BuildWorkflowLogCell.reuseID, for: indexPath)
                if let logCell = cell as? BuildWorkflowLogCell, let run = self?.results[target] {
                    logCell.show(run.logs[step]?.lines ?? [], attempt: run.attempt)
                }
                return cell
            }
            if content.row == .resources {
                return self?.resourceCell
            }
            let cell = tableView.dequeueReusableCell(withIdentifier: "Build", for: indexPath)
            self?.configure(cell, value: content)
            return cell
        }
        dataSource.headerTitle = { section in
            switch section {
            case .progress: String(localized: "Steps")
            case .summary, .outcome, .resources: nil
            }
        }
        start()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        startResourceMonitoring()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopResourceMonitoring()
    }

    private func startResourceMonitoring() {
        stopResourceMonitoring()
        resourceMonitor.reset()
        resourceCell.show(resourceMonitor.sample())
        resourceTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.resourceCell.show(self.resourceMonitor.sample())
            }
        }
    }

    private func stopResourceMonitoring() {
        resourceTimer?.invalidate()
        resourceTimer = nil
    }

    // MARK: - Rows

    override func tableView(_: UITableView, estimatedHeightForRowAt indexPath: IndexPath) -> CGFloat {
        if case .log = dataSource?.itemIdentifier(for: indexPath) { return BuildWorkflowLogCell.estimatedHeight }
        switch dataSource?.itemIdentifier(for: indexPath) {
        case .resources?: return 64
        default: return 52
        }
    }

    override func tableView(_: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        // A prepared cell may become visible after the last batched refresh.
        guard let cell = cell as? BuildWorkflowLogCell,
              case let .log(target, step) = dataSource.itemIdentifier(for: indexPath),
              let run = results[target]
        else { return }
        cell.show(run.logs[step]?.lines ?? [], attempt: run.attempt)
    }

    override func tableView(_: UITableView, willSelectRowAt indexPath: IndexPath) -> IndexPath? {
        guard case .stage = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return indexPath
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard case let .stage(target, step) = dataSource.itemIdentifier(for: indexPath) else { return }
        let row = Row.log(target, step)
        expandedStep = expandedStep == row ? nil : row
        pendingReveal = expandedStep
        updateRows()
    }

    private func configure(_ cell: UITableViewCell, value: RowContent) {
        var content: UIListContentConfiguration = switch value.row {
        case .finding: .explanatoryCell()
        default: .stackedValueCell()
        }
        content.text = value.text
        content.secondaryText = value.secondaryText
        content.secondaryTextProperties.color = .secondaryLabel
        if case .summary = value.row {
            updateStepCount(value.trailing, on: cell)
        } else if cell.accessoryView != nil {
            cell.accessoryView = nil
        }
        cell.selectionStyle = .none
        cell.isAccessibilityElement = true
        cell.accessibilityTraits = .staticText
        switch value.row {
        case .install:
            content.textProperties.numberOfLines = 0
            content.textProperties.color = .secondaryLabel
        case .summary:
            content.textProperties.font = .preferredFont(forTextStyle: .headline)
            content.secondaryTextProperties.numberOfLines = 0
        case .stage, .log, .resources:
            break // rendered by their own cells
        case let .outcome(target):
            content.textProperties.numberOfLines = 0
            content.secondaryTextProperties.numberOfLines = 0
            let stopped = results[target]?.state == .cancelled
            content.image = UIImage(systemName: stopped ? "stop.circle.fill" : "exclamationmark.triangle.fill")
            content.imageProperties.tintColor = stopped ? .secondaryLabel : .systemRed
        case .finding:
            content.image = UIImage(systemName: "exclamationmark.triangle.fill")
            content.imageProperties.tintColor = .systemOrange
            content.textProperties.numberOfLines = 0
            content.secondaryTextProperties.numberOfLines = 0
        }
        cell.contentConfiguration = content
        cell.accessibilityLabel = value.text
        cell.accessibilityValue = [value.secondaryText, value.trailing].compactMap { $0 }.joined(separator: ", ")
    }

    @objc private dynamic func updateStepCount(_ text: String?, on cell: UITableViewCell) {
        // A clock tick reconfigures this row without changing its step count.
        if let label = cell.accessoryView as? UILabel {
            guard label.text != text else { return }
            label.text = text
            label.sizeToFit()
            return
        }
        let label = UILabel()
        label.font = .monospacedDigitSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .regular)
        label.textColor = .secondaryLabel
        label.text = text
        label.sizeToFit()
        cell.accessoryView = label
    }

    @objc private dynamic func updateRows(clockTick: Bool = false) {
        let now = Date()
        let stages = Stage.stages(for: method)
        var sections: [(Section, [RowContent])] = []
        for target in targets {
            let result = results[target]
            let stepNumber = result.flatMap { stages.firstIndex(of: $0.clock.current) }.map { $0 + 1 } ?? 0
            let status: String
            switch result?.state {
            case .succeeded: status = String(localized: "Completed")
            case .cancelled: status = String(localized: "Stopped")
            case .failed: status = String(localized: "Failed")
            default:
                if result != nil {
                    status = String(localized: "In Progress")
                } else if work != nil {
                    status = String(localized: "Waiting")
                } else {
                    status = String(localized: "Not Started")
                }
            }
            let summary = RowContent(
                row: .summary(target),
                text: isAppArchive ? configurationTitle : target.rawValue,
                secondaryText: [status, result.map { BuildWorkflowDuration.format($0.clock.elapsed(now: now)) }].compactMap(\.self).joined(separator: " · "),
                trailing: "\(stepNumber) / \(stages.count)",
            )
            sections.append((.summary(target), [summary]))
            // A target with no attempt yet is a compact queued card.
            guard let result else { continue }
            var steps: [RowContent] = []
            for step in stages {
                let log = Row.log(target, step)
                let expanded = expandedStep == log
                let duration = result.clock.duration(of: step, now: now)
                let symbol: String
                let detail: String
                if step == result.clock.current {
                    switch result.state {
                    case .succeeded: symbol = "checkmark.circle.fill"
                    case .cancelled: symbol = "stop.circle"
                    case .failed: symbol = "exclamationmark.circle.fill"
                    default: symbol = "hourglass"
                    }
                    detail = status
                } else if duration != nil {
                    symbol = "checkmark.circle.fill"
                    detail = String(localized: "Completed")
                } else {
                    symbol = "circle"
                    detail = String(localized: "Not Started")
                }
                steps.append(RowContent(
                    row: .stage(target, step),
                    text: step.title,
                    secondaryText: detail,
                    trailing: duration.map(BuildWorkflowDuration.format) ?? "—",
                    symbol: symbol,
                    expanded: expanded,
                ))
                if expanded { steps.append(RowContent(row: log, text: nil, secondaryText: nil)) }
            }
            sections.append((.progress(target), steps))
            var rows: [RowContent] = []
            if let message = result.message {
                let title = result.state == .cancelled ? String(localized: "Stopped") : String(localized: "Failed")
                rows.append(RowContent(row: .outcome(target), text: title, secondaryText: EnvironmentTaskProgress.readableDetail(message)))
            }
            rows += result.findings.enumerated().map { index, finding in
                RowContent(row: .finding(target, index), text: DistributionAdvice.title(of: finding), secondaryText: DistributionAdvice.advice(for: finding))
            }
            if let installStatus { rows.append(RowContent(row: .install, text: installStatus)) }
            if !rows.isEmpty { sections.append((.outcome(target), rows)) }
        }
        sections.append((.resources, [RowContent(row: .resources)]))
        dataSource.update(sections, reconfigure: true, animatingDifferences: clockTick ? false : nil) { [weak self] in
            self?.revealExpandedStep()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        revealExpandedStep()
    }

    @objc private dynamic func revealExpandedStep() {
        guard let row = pendingReveal, expandedStep == row,
              let index = dataSource.indexPath(for: row), index.row > 0, tableView.window != nil,
              !tableView.isDragging, !tableView.isDecelerating
        else { return }
        pendingReveal = nil
        tableView.layoutIfNeeded()
        let header = IndexPath(row: index.row - 1, section: index.section)
        let area = tableView.rectForRow(at: header).union(tableView.rectForRow(at: index))
        let available = tableView.bounds.height - tableView.adjustedContentInset.top - tableView.adjustedContentInset.bottom
        if area.height <= available {
            tableView.scrollRectToVisible(area, animated: false)
        } else {
            tableView.scrollToRow(at: header, at: .top, animated: false)
        }
    }

    @objc private dynamic func updateNavigation() {
        let running = work != nil
        navigationController?.isModalInPresentation = running
        navigationItem.hidesBackButton = running
        var buttons: [UIBarButtonItem] = []
        if running {
            buttons.append(UIBarButtonItem(
                title: String(localized: "Stop"),
                primaryAction: UIAction { [weak self] _ in self?.work?.cancel() },
            ))
        } else {
            let finishedCount = items.count
            if finishedCount > 0 { buttons.append(distributeButton) }
            if finishedCount < targets.count {
                buttons.append(UIBarButtonItem(
                    title: String(localized: "Retry"),
                    primaryAction: UIAction { [weak self] _ in self?.start() },
                ))
            }
        }
        navigationItem.rightBarButtonItems = buttons + [moreButton]
    }

    // MARK: - The build

    @objc private dynamic func start() {
        guard work == nil, !isPreparingPackage else { return }
        let pending = queue.pending.compactMap(BuildBootstrap.init(rawValue:))
        guard !pending.isEmpty else { return }
        for target in pending { results[target] = nil }
        expandedStep = nil
        pendingReveal = nil
        work = Task { [weak self] in
            guard let self else { return }
            var completed = 0
            for target in pending {
                guard !Task.isCancelled else { break }
                results[target] = Result()
                appendGlobalLog("▸ " + (isAppArchive ? configurationTitle : target.rawValue))
                revealLatest(.preparing, target: target)
                updateRows()
                do {
                    try Task.checkCancellation()
                    let artifact = try await build(projectID: projectID, target: target)
                    results[target]?.artifact = artifact
                    results[target]?.state = .succeeded
                    queue.markSucceeded(target.rawValue)
                    completed += 1
                } catch {
                    let cancelled = Task.isCancelled || error is CancellationError
                    results[target]?.state = cancelled ? .cancelled : .failed
                    let message = cancelled ? String(localized: "Distribution stopped. You can try again.") : error.readableMessage
                    results[target]?.message = message
                    if let step = results[target]?.clock.current {
                        revealLatest(step, target: target)
                        appendLog(message, target: target, step: step, tone: cancelled ? .normal : .error, diagnosticMessage: message)
                    }
                    if logLines.last != message, logLines.last?.hasSuffix(": " + message) != true {
                        appendGlobalLog(message)
                    }
                    results[target]?.clock.finish(at: Date())
                    if cancelled { break }
                    updateRows()
                }
            }
            ticker?.cancel()
            ticker = nil
            work = nil
            updateNavigation()
            updateRows()
            refreshVisibleLog()
            if completed > 0 { StarPrompt.buildsCompleted(completed, from: self) }
            if isIPA, artifact?.isIPA == true, presentedViewController == nil { askToInstall() }
        }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                updateRows(clockTick: true)
            }
        }
        updateNavigation()
        updateRows()
    }

    private func build(projectID: String, target: BuildBootstrap) async throws -> BuildArtifact {
        let handle = try await ApelinService.app.buildStart(
            projectID: projectID,
            configuration: configuration,
            bootstrap: target,
        )
        return try await withTaskCancellationHandler {
            var artifact: BuildArtifact?
            var terminal: (state: TaskState, date: Date, message: String?)?
            for try await event in ApelinService.app.events(of: handle) {
                try Task.checkCancellation()
                record(event, target: target)
                if event.kind == "artifact" {
                    // persisted-read: a live task event, not saved data
                    artifact = try event.payload?.decode(BuildArtifact.self)
                } else if event.kind == TaskEvent.stateKind,
                          let raw = event.payload?["state"]?.stringValue,
                          let state = TaskState(rawValue: raw), state.isTerminal
                {
                    terminal = (state, event.time, event.payload?["message"]?.stringValue)
                }
            }
            let end = terminal?.date ?? Date()
            if Task.isCancelled || terminal?.state == .cancelled {
                results[target]?.clock.finish(at: end)
                throw CancellationError()
            }
            guard terminal?.state == .succeeded, let artifact, artifact.bootstrap == target.rawValue,
                  artifact.isIPA == isIPA, artifact.isAPK == (method == .android) else {
                results[target]?.clock.finish(at: end)
                throw ApelinError(
                    .internal,
                    terminal?.message ?? (method == .android
                        ? String(localized: "The APK could not be built. Check the Gradle build log and try again.")
                        : method == .script
                        ? String(localized: "The package could not be built. Check the build script’s log and try again.")
                        : String(localized: "The package could not be built. Check the project’s build description and try again.")),
                )
            }
            if results[target]?.clock.enter(.readyToDistribute, at: end) == true {
                revealLatest(.readyToDistribute, target: target)
                let line = String(localized: "Ready to Distribute")
                appendGlobalLog(line)
                appendLog(line, target: target, step: .readyToDistribute)
            }
            results[target]?.clock.finish(at: end)
            return artifact
        } onCancel: {
            Task { try? await ApelinService.app.buildCancel(taskID: handle.taskID) }
        }
    }

    private func revealLatest(_ step: Stage, target: BuildBootstrap) {
        let row = Row.log(target, step)
        expandedStep = row
        pendingReveal = row
    }

    private func appendLog(
        _ line: String,
        target: BuildBootstrap,
        step: Stage,
        tone: BuildWorkflowLog.Tone? = nil,
        diagnosticMessage: String? = nil,
        location: String? = nil,
    ) {
        if let diagnosticMessage, let tone {
            results[target]?.logs[step, default: BuildWorkflowLog()].diagnostic(line, message: diagnosticMessage, tone: tone, location: location)
        } else {
            results[target]?.logs[step, default: BuildWorkflowLog()].append(line, tone: tone)
        }
        guard expandedStep == .log(target, step), logRefresh == nil else { return }
        logRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self else { return }
            logRefresh = nil
            refreshVisibleLog()
        }
    }

    @objc private dynamic func refreshVisibleLog() {
        guard case let .log(target, step) = expandedStep, let run = results[target],
              let index = dataSource.indexPath(for: .log(target, step)),
              let cell = tableView.cellForRow(at: index) as? BuildWorkflowLogCell
        else { return }
        cell.show(run.logs[step]?.lines ?? [], attempt: run.attempt)
    }

    private func record(_ event: TaskEvent, target: BuildBootstrap) {
        guard let step = results[target]?.clock.current else { return }
        results[target]?.clock.observe(at: event.time)
        switch event.kind {
        case "stage":
            guard let name = event.payload?["stage"]?.stringValue else { return }
            let candidate = Stage(event: name, method: method)
            let next = Stage.stages(for: method).contains(candidate) ? candidate : step
            let entered = results[target]?.clock.enter(next, at: event.time) == true
            let line = "▸ " + name
            appendGlobalLog(line)
            appendLog(line, target: target, step: next)
            if entered {
                revealLatest(next, target: target)
                updateRows()
            }
        case "log":
            guard let line = event.payload?["line"]?.stringValue else { return }
            appendGlobalLog(line)
            appendLog(line, target: target, step: step)
        case "diagnostic":
            // persisted-read: a live task event, not saved data
            guard let diagnostic = try? event.payload?.decode(ProjectDiagnostic.self) else { return }
            if diagnostic.code.hasPrefix("distribution.") { results[target]?.findings.append(diagnostic) }
            let tone: BuildWorkflowLog.Tone
            switch diagnostic.severity {
            case .error: tone = .error
            case .warning: tone = .warning
            default: tone = .normal
            }
            let location = [diagnostic.file, diagnostic.line.map { String($0) }, diagnostic.column.map { String($0) }]
                .compactMap(\.self).joined(separator: ":")
            let message = diagnostic.severity.rawValue + ": " + diagnostic.message
            let line = location.isEmpty ? message : location + ": " + message
            appendGlobalLog(line)
            appendLog(line, target: target, step: step, tone: tone, diagnosticMessage: diagnostic.message, location: location)
        case TaskEvent.stateKind:
            guard let state = event.payload?["state"]?.stringValue else { return }
            let message = event.payload?["message"]?.stringValue
            let line = [state, message].compactMap(\.self).joined(separator: ": ")
            appendGlobalLog(line)
            appendLog(line, target: target, step: step, tone: state == TaskState.failed.rawValue ? .error : .normal,
                      diagnosticMessage: message)
        default:
            break
        }
    }

    private func appendGlobalLog(_ line: String) {
        logLines.append(line)
        logPage?.update(logLines)
    }

    @objc private dynamic func openLog() {
        let page = TaskLogController(lines: logLines)
        logPage = page
        navigationController?.pushViewController(page, animated: true)
    }

    @objc private dynamic func shareLog() {
        guard !logLines.isEmpty, presentedViewController == nil else { return }
        let share = UIActivityViewController(activityItems: [logLines.joined(separator: "\n")], applicationActivities: nil)
        share.popoverPresentationController?.barButtonItem = moreButton
        present(share, animated: true)
    }

    /// The completed targets' packages, in build order, for sharing or publishing.
    private var items: [DistributionPublishing.Item] {
        targets.compactMap { target in
            guard let artifact = results[target]?.artifact else { return nil }
            return DistributionPublishing.Item(
                path: artifact.path,
                digest: artifact.digest,
                packageID: artifact.packageID,
                version: artifact.version,
                bootstrap: target,
            )
        }
    }

    private func sharePackage(_ item: DistributionPublishing.Item, from anchor: UIBarButtonItem) {
        guard work == nil, !isPreparingPackage else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.share(item, from: self, anchor: anchor)
            isPreparingPackage = false
        }
    }

    @objc private dynamic func publish() {
        let packages = items
        guard !isAppArchive, !packages.isEmpty, work == nil, !isPreparingPackage else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.publish(packages, from: self)
            isPreparingPackage = false
        }
    }

    @objc private dynamic func publishRelease() {
        let packages = items
        guard !isAppArchive, !packages.isEmpty, work == nil, !isPreparingPackage else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.release(packages, projectName: projectName, from: self)
            isPreparingPackage = false
        }
    }

    // MARK: - Installing the app

    /// Asked once the build has made an `.ipa`: the app can go on this
    /// device from here, the file being signed by the host as it installs.
    private func askToInstall() {
        guard installWork == nil, presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: String(localized: "Install on This Device?"),
            message: nil,
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: String(localized: "Not Now"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Install"), style: .default) { [weak self] _ in
            self?.install()
        })
        present(alert, animated: true)
    }

    /// The host unpacks the `.ipa`, signs it with the bootstrap's `ldid`
    /// and registers it with `uicache`, so the app appears on the Home
    /// Screen; its task's own outcome is what the row below says.
    @objc private dynamic func install() {
        guard installWork == nil, let artifact else { return }
        installStatus = String(localized: "Installing…")
        updateRows()
        installWork = Task { [weak self] in
            guard let self else { return }
            var failure: String?
            var succeeded = false
            do {
                let handle = try await ApelinService.app.installPackage(
                    artifactID: artifact.artifactID,
                    digest: artifact.digest,
                )
                for try await event in ApelinService.app.events(of: handle) {
                    if event.kind == TaskEvent.stateKind {
                        succeeded = event.payload?["state"]?.stringValue == TaskState.succeeded.rawValue
                        failure = event.payload?["message"]?.stringValue
                    }
                }
            } catch {
                failure = error.readableMessage
            }
            installStatus = succeeded
                ? String(localized: "Installed. Open it from the Home Screen.")
                : failure ?? String(localized: "The app could not be installed.")
            installWork = nil
            updateRows()
        }
    }
}
