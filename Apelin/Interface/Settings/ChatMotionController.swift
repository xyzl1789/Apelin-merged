import UIKit

final class ChatMotionController: TableController {
    private typealias Effect = ChatMotion.Effect
    private enum Section: Hashable { case general, output, navigation, tasks, medals, energy }
    private struct Row: Equatable {
        let effect: Effect?
        let selected: Bool
        let active: Bool
        var detail = ""
        var badge: ChatMilestone?
    }

    private lazy var rows = TableDataSource<Section, String, Row>(
        tableView: tableView, identifier: { $0.badge.map { "badge-" + $0.rawValue } ?? $0.effect?.rawValue ?? "style" }
    ) { [weak self] _, _, value in self?.makeCell(value) }

    init() {
        super.init(style: .insetGrouped)
        title = Effect.master.title
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError() }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        rebuildRows()
    }

    @objc dynamic private func rebuildRows() {
        let on = ChatMotion.selected(.master)
        func item(_ effect: Effect) -> Row {
            Row(effect: effect, selected: ChatMotion.selected(effect), active: effect == .master || on)
        }
        rows.update([
            (.general, [item(.master), Row(effect: nil, selected: false, active: on, detail: ChatMotion.styles[ChatMotion.style])]),
            (.output, [item(.ink), item(.comet), item(.code), item(.plane)]),
            (.navigation, [item(.stars), item(.radar), item(.pin), item(.lens), item(.pulse), item(.galaxy), item(.transfer), item(.ring)]),
            (.tasks, [item(.tools), item(.factory), item(.finish), item(.flip), item(.pet), item(.crown), item(.achievements)]),
            (.medals, on && ChatMotion.selected(.achievements) ? ChatMilestone.allCases.filter { $0.earned }.map {
                Row(effect: nil, selected: true, active: true, badge: $0)
            } : []),
            (.energy, [item(.power)]),
        ], animatingDifferences: false)
    }

    private func makeCell(_ row: Row) -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        var content = UIListContentConfiguration.valueCell()
        content.textProperties.numberOfLines = 0
        if let badge = row.badge {
            content.text = badge.icon + "  " + badge.title
            cell.selectionStyle = .none
        } else if let effect = row.effect {
            content.text = effect.title
            let control = UISwitch()
            control.accessibilityLabel = effect.title
            control.isOn = row.selected
            control.isEnabled = row.active
            control.addAction(UIAction { [weak self, weak control] _ in
                guard let control else { return }
                ChatMotion.set(effect, to: control.isOn)
                self?.rebuildRows()
            }, for: .valueChanged)
            cell.accessoryView = control
            cell.selectionStyle = .none
        } else {
            content.text = String(localized: "Motion Style")
            content.secondaryText = row.detail
            cell.accessoryType = .disclosureIndicator
        }
        if !row.active { content.textProperties.color = .tertiaryLabel }
        cell.isUserInteractionEnabled = row.active
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = rows.value(at: indexPath), row.active, row.effect == nil, row.badge == nil else { return }
        let page = SettingChoiceController(title: String(localized: "Motion Style"), options: ChatMotion.styles,
                                           selected: ChatMotion.style) { ChatMotion.chooseStyle($0) }
        navigationController?.pushViewController(page, animated: true)
    }
}
