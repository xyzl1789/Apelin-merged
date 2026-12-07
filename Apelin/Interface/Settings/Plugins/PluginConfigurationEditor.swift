import ApelinCore
import UIKit

/// 详情内联配置与独立配置页共用，不通过界面文字构造新的授权或配置快照。
@MainActor
final class PluginConfigurationEditor {
    private var record: InstalledPlugin
    private(set) var snapshot: PluginConfigurationSnapshot?
    private(set) var busy = false
    private(set) var hint = "正在核对插件配置"
    var onChange: (() -> Void)?
    private var operation: Task<Void, Never>?

    init(record: InstalledPlugin) { self.record = record }
    deinit { operation?.cancel() }

    var hasSettings: Bool { (record.native.manifest["settings"] as? [Any])?.isEmpty == false }
    var rowCount: Int { max(1, snapshot?.descriptors.count ?? 0) }

    func reload(_ record: InstalledPlugin) {
        guard !busy else { return }
        self.record = record
        busy = true
        snapshot = nil
        hint = "正在核对插件配置"
        onChange?()
        operation = Task { [weak self] in
            defer { self?.busy = false; self?.operation = nil; self?.onChange?() }
            do {
                let result = try await PluginManagementService.configuration(record)
                try Task.checkCancellation()
                self?.snapshot = result
                self?.hint = "配置按本次审核摘要保存，不改变授权或启动插件。"
            } catch { self?.hint = "配置不可编辑：\(error.localizedDescription)" }
        }
    }

    func cell(at index: Int, enabled: Bool = true) -> UITableViewCell {
        guard let snapshot, snapshot.descriptors.indices.contains(index) else {
            return PluginManagementPresentation.cell(busy ? "正在读取配置…" : "没有可编辑的配置", detail: hint)
        }
        let descriptor = snapshot.descriptors[index]
        let value = snapshot.values[descriptor.key] ?? descriptor.defaultValue
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        var content = UIListContentConfiguration.valueCell()
        content.text = descriptor.displayTitle
        content.textProperties.numberOfLines = 0
        if descriptor.type == .boolean {
            cell.selectionStyle = .none
            let toggle = UISwitch()
            toggle.isOn = value?.boolValue ?? false
            toggle.isEnabled = enabled && !busy
            toggle.accessibilityLabel = descriptor.displayTitle
            if !descriptor.summary.isEmpty { toggle.accessibilityHint = descriptor.summary }
            toggle.addAction(UIAction { [weak self, weak toggle] _ in
                guard let toggle else { return }
                self?.save(snapshot, key: descriptor.key, value: .bool(toggle.isOn))
            }, for: .valueChanged)
            cell.accessoryView = toggle
        } else {
            content.secondaryText = Self.display(value)
            content.secondaryTextProperties.numberOfLines = 0
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = enabled && !busy ? .default : .none
            cell.isUserInteractionEnabled = enabled && !busy
            if !descriptor.summary.isEmpty { cell.accessibilityHint = descriptor.summary }
        }
        cell.contentConfiguration = content
        return cell
    }

    func select(at index: Int, from presenter: UIViewController, anchor: UIView?) {
        guard !busy, let snapshot, snapshot.descriptors.indices.contains(index),
              presenter.presentedViewController == nil else { return }
        let descriptor = snapshot.descriptors[index]
        guard descriptor.type != .boolean else { return }
        if descriptor.type == .select {
            let sheet = UIAlertController(title: descriptor.displayTitle, message: descriptor.summary, preferredStyle: .actionSheet)
            for option in descriptor.options ?? [] {
                sheet.addAction(UIAlertAction(title: option.title, style: .default) { [weak self] _ in
                    self?.save(snapshot, key: descriptor.key, value: .string(option.value))
                })
            }
            sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
            sheet.popoverPresentationController?.sourceView = anchor ?? presenter.view
            sheet.popoverPresentationController?.sourceRect = anchor?.bounds ?? presenter.view.bounds
            sheet.loadViewIfNeeded()
            APPluginNativeSetProtectedRoot(sheet.view, true)
            presenter.present(sheet, animated: !UIAccessibility.isReduceMotionEnabled)
            return
        }
        let alert = UIAlertController(title: descriptor.displayTitle, message: descriptor.summary, preferredStyle: .alert)
        alert.addTextField {
            $0.text = Self.display(snapshot.values[descriptor.key] ?? descriptor.defaultValue)
            $0.accessibilityLabel = descriptor.displayTitle
            $0.autocorrectionType = .no
            if descriptor.type == .number { $0.keyboardType = .numbersAndPunctuation }
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self, weak alert] _ in
            let text = alert?.textFields?.first?.text ?? ""
            if descriptor.type == .number {
                guard let value = Double(text), value.isFinite else {
                    self?.hint = "请输入有限数字；未保存无效值。"
                    self?.onChange?()
                    return
                }
                self?.save(snapshot, key: descriptor.key, value: .number(value))
            } else {
                self?.save(snapshot, key: descriptor.key, value: .string(text))
            }
        })
        alert.loadViewIfNeeded()
        APPluginNativeSetProtectedRoot(alert.view, true)
        presenter.present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    private func save(_ snapshot: PluginConfigurationSnapshot, key: String, value: JSONValue) {
        guard !busy,
              snapshot.record.identifier == record.identifier,
              snapshot.record.reviewDigest == record.reviewDigest else { return }
        busy = true
        onChange?()
        operation = Task { [weak self] in
            defer { self?.busy = false; self?.operation = nil; self?.onChange?() }
            do {
                let result = try await PluginManagementService.saveConfiguration(snapshot, key: key, value: value)
                self?.snapshot = result
                self?.hint = "配置写后回读已确认；未改变授权或启动插件。"
            } catch {
                self?.snapshot = nil
                self?.hint = "保存未确认：\(error.localizedDescription)；请重新读取实际配置。"
            }
        }
    }

    private static func display(_ value: JSONValue?) -> String {
        switch value {
        case let .string(text): return text
        case let .number(number):
            let text = String(number)
            return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
        case let .bool(value): return value ? "开启" : "关闭"
        default: return ""
        }
    }
}
