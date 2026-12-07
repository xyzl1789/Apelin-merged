import ApelinCore
import UIKit

/// 编辑器保留固定快照保存及写后回读，不从显示值重建授权。
@MainActor
final class PluginConfigurationEditor {
    private var record: InstalledPlugin
    private(set) var snapshot: PluginConfigurationSnapshot?
    private(set) var busy = false
    private(set) var hint = ""
    var onChange: (() -> Void)?
    var onError: ((String) -> Void)?
    private var operation: Task<Void, Never>?

    init(record: InstalledPlugin) { self.record = record }
    deinit { operation?.cancel() }
    var hasSettings: Bool { (record.native.manifest["settings"] as? [Any])?.isEmpty == false }
    var rowCount: Int { snapshot?.descriptors.count ?? 0 }

    func reload(_ record: InstalledPlugin) {
        guard !busy else { return }
        self.record = record
        busy = true
        snapshot = nil
        onChange?()
        operation = Task { [weak self] in
            defer { self?.busy = false; self?.operation = nil; self?.onChange?() }
            do {
                let result = try await PluginManagementService.configuration(record)
                try Task.checkCancellation()
                self?.snapshot = result
            } catch is CancellationError { }
            catch { self?.report(error.localizedDescription) }
        }
    }

    func cell(at index: Int, enabled: Bool = true) -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        guard let snapshot, snapshot.descriptors.indices.contains(index) else { return cell }
        let descriptor = snapshot.descriptors[index]
        let value = snapshot.values[descriptor.key] ?? descriptor.defaultValue
        if descriptor.type == .boolean {
            var content = UIListContentConfiguration.cell()
            content.text = descriptor.displayTitle
            cell.contentConfiguration = content
            cell.selectionStyle = .none
            let toggle = UISwitch()
            toggle.isOn = value?.boolValue ?? false
            toggle.isEnabled = enabled && !busy
            toggle.accessibilityLabel = descriptor.displayTitle
            toggle.addAction(UIAction { [weak self, weak toggle] _ in
                guard let self, let toggle else { return }
                let selected = toggle.isOn
                toggle.setOn(value?.boolValue ?? false, animated: false)
                save(snapshot, key: descriptor.key, value: .bool(selected))
            }, for: .valueChanged)
            cell.accessoryView = toggle
        } else {
            var content = UIListContentConfiguration.valueCell()
            content.text = descriptor.displayTitle
            content.secondaryText = Self.display(value)
            cell.contentConfiguration = content
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = enabled && !busy ? .default : .none
            cell.isUserInteractionEnabled = enabled && !busy
        }
        return cell
    }

    func select(at index: Int, from presenter: UIViewController, anchor _: UIView?) {
        guard !busy, let snapshot, snapshot.descriptors.indices.contains(index), presenter.presentedViewController == nil else { return }
        let descriptor = snapshot.descriptors[index]
        guard descriptor.type != .boolean else { return }
        if descriptor.type == .select, let options = descriptor.options, !options.isEmpty {
            let sheet = UIAlertController(title: descriptor.displayTitle, message: nil, preferredStyle: .actionSheet)
            for option in options {
                sheet.addAction(UIAlertAction(title: option.title, style: .default) { [weak self] _ in
                    self?.save(snapshot, key: descriptor.key, value: .string(option.value))
                })
            }
            sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
            sheet.popoverPresentationController?.sourceView = presenter.view
            sheet.loadViewIfNeeded()
            APPluginNativeSetProtectedRoot(sheet.view, true)
            presenter.present(sheet, animated: !UIAccessibility.isReduceMotionEnabled)
            return
        }
        let alert = UIAlertController(title: descriptor.displayTitle, message: descriptor.summary.isEmpty ? nil : descriptor.summary, preferredStyle: .alert)
        alert.addTextField {
            $0.text = Self.display(snapshot.values[descriptor.key] ?? descriptor.defaultValue)
            if descriptor.type == .number { $0.keyboardType = .decimalPad }
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Save"), style: .default) { [weak self, weak alert] _ in
            guard let self, let text = alert?.textFields?.first?.text else { return }
            if descriptor.type == .number {
                // 类型与有限值门禁不能因复刻上游的失败回退为字符串而放宽。
                guard let value = Double(text), value.isFinite else { return }
                save(snapshot, key: descriptor.key, value: .number(value))
            } else { save(snapshot, key: descriptor.key, value: .string(text)) }
        })
        alert.loadViewIfNeeded()
        APPluginNativeSetProtectedRoot(alert.view, true)
        presenter.present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    private func save(_ snapshot: PluginConfigurationSnapshot, key: String, value: JSONValue) {
        guard !busy, snapshot.record.identifier == record.identifier, snapshot.record.reviewDigest == record.reviewDigest else { return }
        busy = true
        onChange?()
        operation = Task { [weak self] in
            defer { self?.busy = false; self?.operation = nil; self?.onChange?() }
            do {
                let result = try await PluginManagementService.saveConfiguration(snapshot, key: key, value: value)
                self?.snapshot = result
            } catch {
                self?.snapshot = nil
                self?.report(error.localizedDescription)
            }
        }
    }
    private func report(_ message: String) {
        hint = message
        onError?(message)
    }
    private static func display(_ value: JSONValue?) -> String {
        guard let value else { return "" }
        switch value {
        case let .string(text): return text
        case let .number(number):
            return number.truncatingRemainder(dividingBy: 1) == 0 ? String(format: "%.0f", number) : String(number)
        case let .bool(value): return value ? String(localized: "On") : String(localized: "Off")
        case .null: return ""
        default: return (try? String(decoding: JSONEncoder().encode(value), as: UTF8.self)) ?? ""
        }
    }
}
