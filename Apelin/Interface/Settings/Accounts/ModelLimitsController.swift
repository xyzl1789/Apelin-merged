import ApelinProtocol
import UIKit

/// 两个设置入口共用单模型参数，只有通过校验并确认后才写入。
final class ModelLimitsController: TableController {
    @objc dynamic var onSave: (() -> Void)?

    private let provider: AgentProvider
    private let storeID: String?
    private let model: String
    private let automatic: AgentModelLimits?
    /// 模型目录是否报告这个模型会思考；开关默认跟随它。
    private let catalogSupportsReasoning: Bool
    private let automaticImages: Bool?
    private let imageSwitch = UISwitch()
    private var editedImages = false
    private var editedReasoning = false
    private let reasoningSwitch = UISwitch()
    private let windowField = UITextField()
    private let outputField = UITextField()
    private lazy var cells: [Section: UITableViewCell] = [
        .window: cell(containing: windowField),
        .output: cell(containing: outputField),
        .thinking: switchCell(reasoningSwitch, title: Self.title(.thinking)),
        .images: switchCell(imageSwitch, title: Self.title(.images)),
    ]

    private enum Section: Hashable {
        case window
        case output
        case thinking
        case images
    }

    private lazy var dataSource = TableDataSource<Section, Section, Section>(
        tableView: tableView,
        identifier: { $0 },
    ) { [weak self] _, _, section in
        self?.cells[section]
    }

    init(provider: AgentProvider, storeID: String? = nil, model: String, automatic: AgentModelLimits?,
         catalogSupportsReasoning: Bool = false, automaticImages: Bool? = nil) {
        self.provider = provider
        self.storeID = storeID
        self.model = model
        self.automatic = automatic
        self.catalogSupportsReasoning = catalogSupportsReasoning
        self.automaticImages = automaticImages
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(provider:model:automatic:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = model
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: String(localized: "Save"),
            primaryAction: UIAction { [weak self] _ in self?.saveLimits() },
        )
        tableView.keyboardDismissMode = .interactive
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        let saved = ModelLimitsStore.limits(for: provider, storeID: storeID, model: model)
        configure(windowField, title: Self.title(.window), value: saved?.contextWindow, automatic: automatic?.contextWindow)
        configure(outputField, title: Self.title(.output), value: saved?.maxOutputTokens, automatic: automatic?.maxOutputTokens)
        // the automatic reply follows the window typed (at most a quarter of it)
        windowField.addAction(UIAction { [weak self] _ in self?.updateOutputPlaceholder() }, for: .editingChanged)
        updateOutputPlaceholder()
        dataSource.headerTitle = { Self.title($0) }
        let values = ModelParameters.values(for: provider, storeID: storeID, model: model)
        reasoningSwitch.isOn = values.reasoning ?? catalogSupportsReasoning
        reasoningSwitch.addAction(UIAction { [weak self] _ in self?.editedReasoning = true }, for: .valueChanged)
        imageSwitch.isOn = values.acceptsImages ?? automaticImages ?? true
        imageSwitch.addAction(UIAction { [weak self] _ in self?.editedImages = true }, for: .valueChanged)
        dataSource.footerTitle = { section in
            switch section {
            case .window:
                let share = AgentContextBudget.automaticCompaction.formatted(.percent)
                return String(localized: "The total tokens a model can process at once. Apelin compacts the chat when the context reaches \(share) of this window.")
            case .output:
                return String(localized: "The maximum tokens one reply can use, including the model’s thinking. Leave a field empty to use the automatic value. A custom value cannot exceed what the server allows.")
            case .images:
                return String(localized: "Sends images to this model. When this is off, the model is told that an image was left out.")
            case .thinking:
                return String(localized: "Shows the thinking level selector for this model in chat. Turn this on only for models that support reasoning effort.")
            }
        }
        var sections: [(Section, [Section])] = [(.window, [.window]), (.output, [.output]), (.thinking, [.thinking])]
        if provider != .trae && provider != .traeIntl { sections.append((.images, [.images])) }
        dataSource.update(sections)
    }

    private static func title(_ section: Section) -> String {
        switch section {
        case .window: String(localized: "Context Window")
        case .output: String(localized: "Maximum Output")
        case .thinking: String(localized: "Thinking Levels")
        case .images: String(localized: "Image Input")
        }
    }

    private func configure(_ field: UITextField, title: String, value: Int?, automatic: Int?) {
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.keyboardType = .numberPad
        field.clearButtonMode = .whileEditing
        field.accessibilityLabel = title
        // plain digits, which read back in every locale
        field.text = value.map(String.init)
        field.placeholder = Self.placeholder(automatic)
    }

    private static func placeholder(_ automatic: Int?) -> String {
        automatic.map { String(localized: "Automatic (\($0.formatted()))") } ?? String(localized: "Automatic")
    }

    /// The automatic reply a session would ask for with the window as it is
    /// typed: the model's own, at most a quarter of a window set
    /// (`AgentModelLimits.automaticOutput`).
    @objc private dynamic func updateOutputPlaceholder() {
        let typed: Int? = switch Self.number(in: windowField) {
        case let .success(window): window.flatMap { AgentModelLimits.contextWindowRange.contains($0) ? $0 : nil }
        case .failure: nil
        }
        outputField.placeholder = Self.placeholder(AgentModelLimits.automaticOutput(automatic?.maxOutputTokens, window: typed))
    }

    @objc private dynamic func cell(containing input: UIView) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        cell.isAccessibilityElement = false
        input.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(input)
        let margins = cell.contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            input.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            input.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            input.topAnchor.constraint(equalTo: margins.topAnchor),
            input.bottomAnchor.constraint(equalTo: margins.bottomAnchor),
            cell.contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 52),
        ])
        return cell
    }

    private func switchCell(_ toggle: UISwitch, title: String) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        var content = cell.defaultContentConfiguration()
        content.text = title
        cell.contentConfiguration = content
        toggle.accessibilityLabel = title
        toggle.onTintColor = .tintColor
        cell.accessoryView = toggle
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch dataSource.value(at: indexPath) {
        case .window: windowField.becomeFirstResponder()
        case .output: outputField.becomeFirstResponder()
        case .thinking:
            reasoningSwitch.setOn(!reasoningSwitch.isOn, animated: true)
            editedReasoning = true
        case .images:
            imageSwitch.setOn(!imageSwitch.isOn, animated: true)
            editedImages = true
        case nil: break
        }
    }

    /// A field's number: nil when it is empty, and a failure when it holds
    /// anything but decimal digits, in any script the keyboard types, with
    /// the locale's grouping and spaces aside.
    private static func number(in field: UITextField) -> Result<Int?, Error> {
        let separators = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",.'\u{2019}\u{066C}"))
        let scalars = (field.text ?? "").unicodeScalars.filter { !separators.contains($0) }
        guard !scalars.isEmpty else { return .success(nil) }
        var value = 0
        for scalar in scalars {
            guard scalar.properties.numericType == .decimal, let digit = scalar.properties.numericValue,
                  value <= (Int.max - Int(digit)) / 10
            else { return .failure(CocoaError(.formatting)) }
            value = value * 10 + Int(digit)
        }
        return .success(value)
    }

    @objc private dynamic func saveLimits() {
        view.endEditing(true)
        guard case let .success(window) = Self.number(in: windowField),
              case let .success(output) = Self.number(in: outputField)
        else {
            presentNotice(
                title: "Invalid Token Limit",
                message: "Enter a whole number of tokens, or leave the field empty to use the automatic value.",
            )
            return
        }
        let limits = AgentModelLimits(contextWindow: window, maxOutputTokens: output)
        let automaticWindow = automatic?.contextWindow
        if let problem = limits.problems(automaticWindow: automaticWindow).first {
            presentNotice(title: "Invalid Token Limit", message: Self.message(problem))
            return
        }
        confirm(limits.warnings(automaticWindow: automaticWindow)[...]) { [weak self] in
            self?.commit(limits)
        }
    }

    /// Asks about each warning in turn, then `save`s; Cancel on any saves
    /// nothing. One alert a warning, so each message is a catalogue key
    /// AlertController translates itself (a message it is given is looked
    /// up again, never shown as it is).
    private func confirm(_ warnings: ArraySlice<AgentModelLimits.Warning>, then save: @escaping () -> Void) {
        guard let warning = warnings.first else {
            save()
            return
        }
        presentConfirmation(title: "Save Token Limits?", message: Self.message(warning), confirmTitle: "Save") { [weak self] in
            self?.confirm(warnings.dropFirst(), then: save)
        }
    }

    private func commit(_ limits: AgentModelLimits) {
        let saved = ModelParameters.values(for: provider, storeID: storeID, model: model)
        var values = saved
        if editedReasoning {
            values.reasoning = reasoningSwitch.isOn == catalogSupportsReasoning ? nil : reasoningSwitch.isOn
        }
        if editedImages {
            values.acceptsImages = imageSwitch.isOn == automaticImages ? nil : imageSwitch.isOn
        }
        ModelLimitsStore.save(limits, for: provider, storeID: storeID, model: model)
        if values != saved { ModelParameters.save(values, for: provider, storeID: storeID, model: model) }
        onSave?()
        navigationController?.popViewController(animated: true)
    }

    // The catalogue keys AlertController looks up, with the numbers as
    // the locale writes them.

    private static func message(_ problem: AgentModelLimits.Problem) -> String.LocalizationValue {
        switch problem {
        case .contextWindowOutOfRange:
            let lower = AgentModelLimits.contextWindowRange.lowerBound.formatted()
            let upper = AgentModelLimits.contextWindowRange.upperBound.formatted()
            return "Enter a context window between \(lower) and \(upper) tokens."
        case .maxOutputOutOfRange:
            let lower = AgentModelLimits.maxOutputRange.lowerBound.formatted()
            let upper = AgentModelLimits.maxOutputRange.upperBound.formatted()
            return "Enter a maximum output between \(lower) and \(upper) tokens."
        case .outputNotBelowWindow:
            return "Enter a maximum output smaller than the context window."
        }
    }

    private static func message(_ warning: AgentModelLimits.Warning) -> String.LocalizationValue {
        switch warning {
        case .smallContextWindow:
            let small = AgentModelLimits.smallContextWindow.formatted()
            return "Apelin sends its instructions and tools with every request, so a context window under \(small) tokens leaves little room for the chat."
        case .outputTakesMostOfWindow:
            return "A maximum output above half the context window leaves little room for the chat, and Apelin will compact the chat sooner."
        case .smallMaxOutput:
            let small = AgentModelLimits.smallMaxOutput.formatted()
            return "A maximum output under \(small) tokens may cut off longer replies and the model’s thinking."
        }
    }
}
