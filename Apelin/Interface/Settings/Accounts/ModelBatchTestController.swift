import ApelinCore
import ApelinProtocol
import UIKit

/// Tests every model in one provider's list without changing which models are
/// enabled. Probes run one at a time so a large catalog does not send a burst
/// of requests to the provider, and the page can be stopped at any point.
final class ModelBatchTestController: TableController {
    private let account: AgentAccount
    private let models: [String]
    private var statuses: [String: State] = [:]
    private var runTask: Task<Void, Never>?
    private var activeHandles: [String: TaskHandle] = [:]
    private var running = false
    private var retryItem: UIBarButtonItem?
    private var stopItem: UIBarButtonItem?

    private enum State: Equatable {
        case waiting
        case testing
        case passed(Double)
        case failed(String)
        case cancelled
    }

    private struct Row: Equatable {
        let id: String
        let title: String
        let detail: String
        let state: State?
    }

    init(account: AgentAccount, models: [String]) {
        self.account = account
        var seen = Set<String>()
        self.models = models.filter { seen.insert($0).inserted }
        statuses = Dictionary(uniqueKeysWithValues: self.models.map { ($0, .waiting) })
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(account:models:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Test Models")
        navigationItem.largeTitleDisplayMode = .never
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")
        retryItem = UIBarButtonItem(
            title: String(localized: "Retry"),
            primaryAction: UIAction { [weak self] _ in self?.start() },
        )
        stopItem = UIBarButtonItem(
            title: String(localized: "Stop"),
            primaryAction: UIAction { [weak self] _ in self?.stop() },
        )
        navigationItem.rightBarButtonItem = retryItem
        updateRows()
        start()
    }

    deinit {
        runTask?.cancel()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isMovingFromParent || isBeingDismissed {
            stop()
        }
    }

    private lazy var dataSource = TableDataSource<Int, String, Row>(
        tableView: tableView,
        identifier: { $0.id },
    ) { [weak self] table, indexPath, row in
        self?.cell(in: table, at: indexPath, row: row)
    }

    private func start() {
        guard !running, !models.isEmpty else { return }
        runTask?.cancel()
        statuses = Dictionary(uniqueKeysWithValues: models.map { ($0, .waiting) })
        activeHandles.removeAll()
        running = true
        navigationItem.rightBarButtonItem = stopItem
        updateRows()
        let models = models
        runTask = Task { [weak self] in
            guard let self else { return }
            for model in models {
                if Task.isCancelled { break }
                statuses[model] = .testing
                updateRows()
                let result = await test(model)
                if Task.isCancelled {
                    statuses[model] = .cancelled
                    break
                }
                statuses[model] = result
                updateRows()
            }
            if Task.isCancelled {
                for model in models where statuses[model] == .waiting {
                    statuses[model] = .cancelled
                }
            }
            running = false
            activeHandles.removeAll()
            navigationItem.rightBarButtonItem = retryItem
            updateRows()
            runTask = nil
        }
    }

    private func stop() {
        guard running else { return }
        runTask?.cancel()
        let handles = Array(activeHandles.values)
        activeHandles.removeAll()
        Task {
            for handle in handles {
                try? await ApelinService.app.agentModelTestCancel(taskID: handle.taskID)
            }
        }
    }

    private func test(_ model: String) async -> State {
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
        let rows = models.map { model in
            Row(
                id: model,
                title: account.displayName(for: model),
                detail: detail(for: statuses[model] ?? .waiting),
                state: statuses[model] ?? .waiting,
            )
        }
        dataSource.update([(0, [summary]), (1, rows)], reconfigure: true)
    }

    private var summaryTitle: String {
        if models.isEmpty { return String(localized: "No models to test.") }
        if running {
            return String(localized: "Testing Models") + " \(completed)/\(models.count)"
        }
        if statuses.values.contains(where: { $0 == .cancelled }) {
            return String(localized: "Cancelled") + " \(completed)/\(models.count)"
        }
        return String(localized: "Completed") + " \(completed)/\(models.count)"
    }

    private var summaryDetail: String {
        let passed = statuses.values.filter { state in
            if case .passed = state { return true }
            return false
        }.count
        let failed = statuses.values.filter { state in
            if case .failed = state { return true }
            return false
        }.count
        return "\(String(localized: "Passed")) \(passed) · \(String(localized: "Failed")) \(failed)"
    }

    private var completed: Int {
        statuses.values.filter { state in
            switch state {
            case .waiting, .testing: false
            case .passed, .failed, .cancelled: true
            }
        }.count
    }

    private func detail(for state: State) -> String {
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
