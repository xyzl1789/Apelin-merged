import ApelinCore
import ApelinProtocol
import UIKit

/// One model's result in the temporary batch test session.
enum ModelBatchTestState: Equatable {
    case waiting
    case testing
    case passed(Double)
    case failed(String)
    case cancelled
}

/// Runs one provider's model probes outside the view controller so the
/// Enable Models page and the independent result page share the same state.
@MainActor
final class ModelBatchTestSession {
    static let didChange = Notification.Name("wiki.qaq.apelin.modelBatchTestChanged")

    let account: AgentAccount
    let models: [String]
    private(set) var statuses: [String: ModelBatchTestState]
    private(set) var running = false
    private var runTask: Task<Void, Never>?
    private var activeHandles: [String: TaskHandle] = [:]

    init(account: AgentAccount, models: [String]) {
        self.account = account
        var seen = Set<String>()
        self.models = models.filter { seen.insert($0).inserted }
        statuses = Dictionary(uniqueKeysWithValues: self.models.map { ($0, .waiting) })
    }

    deinit {
        runTask?.cancel()
    }

    func start() {
        guard !running, !models.isEmpty else { return }
        runTask?.cancel()
        statuses = Dictionary(uniqueKeysWithValues: models.map { ($0, .waiting) })
        activeHandles.removeAll()
        running = true
        notify()
        let models = models
        runTask = Task { [weak self] in
            guard let self else { return }
            for model in models {
                if Task.isCancelled { break }
                statuses[model] = .testing
                notify()
                let result = await test(model)
                if Task.isCancelled {
                    statuses[model] = .cancelled
                    notify()
                    break
                }
                statuses[model] = result
                notify()
            }
            if Task.isCancelled {
                for model in models where statuses[model] == .waiting || statuses[model] == .testing {
                    statuses[model] = .cancelled
                }
                notify()
            }
            running = false
            activeHandles.removeAll()
            notify()
            runTask = nil
        }
    }

    func stop() {
        guard running else { return }
        runTask?.cancel()
        let handles = Array(activeHandles.values)
        activeHandles.removeAll()
        if !handles.isEmpty {
            Task {
                for handle in handles {
                    try? await ApelinService.app.agentModelTestCancel(taskID: handle.taskID)
                }
            }
        }
    }

    private func notify() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    private func test(_ model: String) async -> ModelBatchTestState {
        do {
            let handle = try await ApelinService.app.agentModelTest(
                ModelParameters.testRequest(for: account, model: model),
            )
            activeHandles[model] = handle
            if Task.isCancelled {
                try? await ApelinService.app.agentModelTestCancel(taskID: handle.taskID)
                return .cancelled
            }
            for try await event in ApelinService.app.events(of: handle) {
                if Task.isCancelled {
                    try? await ApelinService.app.agentModelTestCancel(taskID: handle.taskID)
                    return .cancelled
                }
                guard event.kind == TaskEvent.stateKind,
                      let state = event.payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:)),
                      state.isTerminal
                else { continue }
                activeHandles.removeValue(forKey: model)
                if state == .cancelled { return .cancelled }
                if let value = event.payload?[AgentModelTestResponse.stateMember],
                   let report = try? value.decode(AgentModelTestResponse.self)
                {
                    if report.success {
                        return .passed(report.stages.first(where: { $0.name == .total })?.milliseconds ?? 0)
                    }
                    return .failed(report.failure ?? event.payload?["message"]?.stringValue ?? String(localized: "Unavailable"))
                }
                if state == .succeeded { return .passed(0) }
                return .failed(event.payload?["message"]?.stringValue ?? String(localized: "Unavailable"))
            }
            activeHandles.removeValue(forKey: model)
            return Task.isCancelled ? .cancelled : .failed(String(localized: "Unavailable"))
        } catch {
            activeHandles.removeValue(forKey: model)
            return Task.isCancelled ? .cancelled : .failed(error.readableMessage)
        }
    }
}

/// The independent batch test page: it shows every model's detailed result and
/// lets the user stop or retry the same session mapped onto Enable Models.
final class ModelBatchTestController: TableController {
    private let session: ModelBatchTestSession
    private var retryItem: UIBarButtonItem?
    private var stopItem: UIBarButtonItem?

    private struct Row: Equatable {
        let id: String
        let title: String
        let detail: String
        let state: ModelBatchTestState?
    }

    init(session: ModelBatchTestSession) {
        self.session = session
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(session:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Test Models")
        navigationItem.largeTitleDisplayMode = .never
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        retryItem = UIBarButtonItem(
            title: String(localized: "Retry"),
            primaryAction: UIAction { [weak self] _ in self?.session.start() },
        )
        stopItem = UIBarButtonItem(
            title: String(localized: "Stop"),
            primaryAction: UIAction { [weak self] _ in self?.session.stop() },
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sessionChanged),
            name: ModelBatchTestSession.didChange,
            object: session,
        )
        refresh()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            session.stop()
        }
    }

    @objc private dynamic func sessionChanged() {
        refresh()
    }

    private func refresh() {
        navigationItem.rightBarButtonItem = session.running ? stopItem : retryItem
        updateRows()
    }

    private lazy var dataSource = TableDataSource<Int, String, Row>(
        tableView: tableView,
        identifier: { $0.id },
    ) { [weak self] table, indexPath, row in
        self?.cell(in: table, at: indexPath, row: row)
    }

    private func updateRows() {
        dataSource.headerTitle = { section in
            section == 1 ? String(localized: "Models") : nil
        }
        dataSource.footerTitle = { section in
            section == 1 ? String(localized: "Testing does not change which models are enabled.") : nil
        }
        let summary = Row(
            id: "\u{0}summary",
            title: summaryTitle,
            detail: summaryDetail,
            state: nil,
        )
        let rows = session.models.map { model in
            Row(
                id: model,
                title: session.account.displayName(for: model),
                detail: detail(for: session.statuses[model] ?? .waiting),
                state: session.statuses[model] ?? .waiting,
            )
        }
        dataSource.update([(0, [summary]), (1, rows)], reconfigure: true)
    }

    private var summaryTitle: String {
        if session.models.isEmpty { return String(localized: "No models to test.") }
        if session.running {
            return String(localized: "Testing Models") + " \(completed)/\(session.models.count)"
        }
        if session.statuses.values.contains(where: { $0 == .cancelled }) {
            return String(localized: "Cancelled") + " \(completed)/\(session.models.count)"
        }
        return String(localized: "Completed") + " \(completed)/\(session.models.count)"
    }

    private var summaryDetail: String {
        let passed = session.statuses.values.filter { state in
            if case .passed = state { return true }
            return false
        }.count
        let failed = session.statuses.values.filter { state in
            if case .failed = state { return true }
            return false
        }.count
        return "\(String(localized: "Passed")) \(passed) · \(String(localized: "Failed")) \(failed)"
    }

    private var completed: Int {
        session.statuses.values.filter { state in
            switch state {
            case .waiting, .testing: false
            case .passed, .failed, .cancelled: true
            }
        }.count
    }

    private func detail(for state: ModelBatchTestState) -> String {
        switch state {
        case .waiting:
            return String(localized: "Waiting")
        case .testing:
            return String(localized: "Testing…")
        case let .passed(milliseconds):
            return String(localized: "Passed") + " · " + Self.duration(milliseconds)
        case let .failed(reason):
            return String(localized: "Failed") + " · " + reason
        case .cancelled:
            return String(localized: "Cancelled")
        }
    }

    private static func duration(_ milliseconds: Double) -> String {
        let formatter = MeasurementFormatter()
        formatter.unitOptions = .providedUnit
        formatter.unitStyle = .short
        formatter.numberFormatter.maximumFractionDigits = 1
        let measurement = milliseconds >= 1000
            ? Measurement(value: milliseconds / 1000, unit: UnitDuration.seconds)
            : Measurement(value: milliseconds, unit: UnitDuration.milliseconds)
        return formatter.string(from: measurement)
    }

    private func cell(in tableView: UITableView, at indexPath: IndexPath, row: Row) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
        var content = UIListContentConfiguration.subtitleCell()
        content.text = row.title
        content.textProperties.numberOfLines = 0
        content.secondaryText = row.detail
        content.secondaryTextProperties.numberOfLines = 0
        content.secondaryTextProperties.color = .secondaryLabel
        if let state = row.state {
            let symbol: String
            let tint: UIColor
            switch state {
            case .waiting, .testing:
                symbol = "hourglass"
                tint = .secondaryLabel
            case .passed:
                symbol = "checkmark.circle.fill"
                tint = .systemGreen
            case .failed:
                symbol = "xmark.octagon.fill"
                tint = .systemRed
            case .cancelled:
                symbol = "minus.circle.fill"
                tint = .secondaryLabel
            }
            content.image = UIImage(systemName: symbol)
            content.imageProperties.tintColor = tint
        }
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        if row.state == .testing {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            cell.accessoryView = spinner
        } else {
            cell.accessoryView = nil
        }
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = row.title
        cell.accessibilityValue = row.detail
        return cell
    }
}
