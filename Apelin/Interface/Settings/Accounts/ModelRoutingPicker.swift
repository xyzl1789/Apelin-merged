import UIKit

/// 只改上一级表单的草稿，返回表单按「保存」才写入偏好。
final class ModelRoutingPicker: UITableViewController {
    struct Option {
        let id: String
        let title: String
    }

    private let options: [Option]
    private let automatic: String
    private let multiple: Bool
    private let allowEmpty: Bool
    private var selected: [String]?
    private let onChange: ([String]?) -> Void

    init(
        title: String, options: [Option], selected: [String]?, automatic: String = "自动",
        multiple: Bool = true, allowEmpty: Bool = false, onChange: @escaping ([String]?) -> Void,
    ) {
        self.options = options
        self.automatic = automatic
        self.multiple = multiple
        self.allowEmpty = allowEmpty
        self.selected = selected
        self.onChange = onChange
        super.init(style: .insetGrouped)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("请使用选项初始化") }

    private var start: Int { allowEmpty ? 2 : 1 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        options.count + start
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        var content = cell.defaultContentConfiguration()
        let checked: Bool
        if indexPath.row == 0 {
            content.text = automatic
            checked = selected == nil
        } else if indexPath.row < start {
            content.text = "仅标准档位"
            checked = selected?.isEmpty == true
        } else {
            let option = options[indexPath.row - start]
            content.text = option.title
            checked = selected?.contains(option.id) == true
        }
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
        cell.accessoryType = checked ? .checkmark : .none
        if checked { cell.accessibilityTraits.insert(.selected) }
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.row == 0 {
            selected = nil
        } else if indexPath.row < start {
            selected = []
        } else {
            let id = options[indexPath.row - start].id
            if multiple {
                var ids = Set(selected ?? [])
                if !ids.insert(id).inserted { ids.remove(id) }
                selected = ids.isEmpty && !allowEmpty ? nil : options.map(\.id).filter { ids.contains($0) }
            } else {
                selected = [id]
            }
        }
        onChange(selected)
        tableView.reloadData()
        if !multiple { navigationController?.popViewController(animated: true) }
    }
}
