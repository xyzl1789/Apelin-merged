import ApelinCore
import ApelinProtocol
import UIKit

/// 默认全部关闭；每次只写一个选项，写完重新读取，不用乐观显示替代磁盘状态。
@MainActor
final class ProjectObfuscationController: TableController {
    private enum Section: Hashable { case options }
    private struct RowContent: Equatable {
        var name: String
        var title: String
        var detail: String
        var isOn: Bool
        var enabled: Bool
    }

    private let projectName: String
    private let configuration: BuildConfiguration
    @objc private dynamic var projectID: String?
    private var members: [String: Bool] = [:]
    @objc private dynamic var reflectionLevel = "full"
    @objc private dynamic var busy = true
    @objc private dynamic var writing = false
    private var task: Task<Void, Never>?
    private var dataSource: TableDataSource<Section, String, RowContent>!
    private static let optionNames = ["deadStrip", "stripAll", "hideInlines", "swiftReflection", "autoObjCRename", "stringEncryption", "bogusControlFlow", "instructionSubstitution", "cxxObfusheader"]

    init(projectName: String, configuration: BuildConfiguration) {
        self.projectName = projectName
        self.configuration = configuration
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("请使用项目名称及配置初始化") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = configuration == .debug ? "代码保护 · 调试" : "代码保护 · 发布"
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "重新读取", primaryAction: UIAction { [weak self] _ in self?.reload() })
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "ProtectionOption")
        dataSource = TableDataSource(tableView: tableView, identifier: { $0.name }) { [weak self] tableView, indexPath, value in
            let cell = tableView.dequeueReusableCell(withIdentifier: "ProtectionOption", for: indexPath)
            self?.configure(cell, value: value)
            return cell
        }
        dataSource.footerTitle = { _ in
            "这里只提供代码、字符串和符号保护，不等同于反调试。仅影响标题所示配置的新构建，不修改已有安装包。自动改名、字符串加密和 IR 变换不复用编译缓存；不支持安全处理的形状会保留或明确拒绝，不能保证覆盖所有代码。自动改名不支持 Swift 混编；obfusheader 只对 C++、Objective-C++ 和 C++ 互操作生效。动态加载、反射、宏和运行时拼接代码需要单独验证。"
        }
        updateRows()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        guard !busy, let name = dataSource.itemIdentifier(for: indexPath) else { return }
        let enabled = members[name] != true
        if enabled && ["stripAll", "swiftReflection", "autoObjCRename", "stringEncryption", "bogusControlFlow", "instructionSubstitution", "cxxObfusheader"].contains(name) {
            let message: String
            switch name {
            case "stripAll": message = "完整符号裁剪可能影响动态符号查找。仅应用于有裁剪步骤的应用和可执行文件。"
            case "swiftReflection": message = "启用后关闭 Swift 反射元数据，可能影响 Mirror 或依赖反射的代码。关闭此选项会恢复默认元数据。"
            case "autoObjCRename": message = "为可安全识别的 Objective-C 类、协议和方法生成项目共用映射，保留已有排除名单。暂不支持 Swift 混编和构建脚本。运行时拼接或预编译库中的名称仍需手工排除并验证；启用后不复用编译缓存。"
            case "bogusControlFlow": message = "仅为可安全识别的 LLVM IR 控制流加入不透明条件和等价路径；异常处理、协程和其他特殊函数可能保持原样。启用后不复用编译缓存，不保证防逆向强度。"
            case "instructionSubstitution": message = "只替换已知标量整数指令的等价表达式，不支持安全替换的指令保持原样。启用后不复用编译缓存，真实运行语义仍需单独验证。"
            case "stringEncryption": message = "只加密可安全识别的私有字符串常量；运行时元数据、日志格式和无法完整解析的常量会保留。启用后本次构建不复用缓存。"
            default: message = "obfusheader 只适用于 C++、Objective-C++ 或 Swift C++ 互操作，并要求 C++14 或更高标准。"
            }
            let alert = UIAlertController(
                title: "启用此选项？",
                message: message,
                preferredStyle: .alert,
            )
            alert.addAction(UIAlertAction(title: "取消", style: .cancel))
            alert.addAction(UIAlertAction(title: "启用", style: .default) { [weak self] _ in self?.write(name, enabled: true) })
            present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
        } else {
            write(name, enabled: enabled)
        }
    }

    @objc private dynamic func updateRows() {
        navigationItem.rightBarButtonItem?.isEnabled = !busy
        let rows = Self.optionNames.map { name -> RowContent in
            let text: (String, String)
            switch name {
            case "deadStrip": text = ("裁剪未使用代码", "链接时移除未引用代码。")
            case "stripAll": text = ("完整符号裁剪", "只适用于应用和可执行文件，且需要 non-global 裁剪步骤。")
            case "hideInlines": text = ("隐藏 C++ 内联符号", "用于 C++、Objective-C++ 和 Swift 的 C++ 互操作。")
            case "autoObjCRename": text = ("自动 Objective-C 改名", "保守改写可识别的类、协议和方法；沿用已有排除名单，不支持 Swift 混编。")
            case "bogusControlFlow": text = ("伪控制流", "为可安全识别的 LLVM IR 分支加入不透明条件，特殊函数保持原样。")
            case "instructionSubstitution": text = ("指令替换", "将受支持的标量整数运算改写为等价表达式，不改写未知指令。")
            case "stringEncryption": text = ("加密字符串常量", "在 LLVM IR 阶段保护可安全识别的私有字符串，元数据和日志格式保持不变。")
            case "cxxObfusheader": text = ("obfusheader 宏", "向 C++、Objective-C++ 和 Swift C++ 互操作提供 OBF 宏，需要 C++14 或更高标准。")
            default:
                let level = reflectionLevel == "without-names" ? "当前仅隐藏名称。" : reflectionLevel == "none" ? "当前关闭反射元数据。" : "当前保留完整元数据。"
                text = ("精简 Swift 反射", level + "启用会关闭元数据，可能影响反射功能。")
            }
            return RowContent(name: name, title: text.0, detail: text.1, isOn: members[name] == true, enabled: !busy && projectID != nil)
        }
        dataSource.update([(.options, rows)], reconfigure: true)
    }

    private func configure(_ cell: UITableViewCell, value: RowContent) {
        var content = UIListContentConfiguration.subtitleCell()
        content.text = value.title
        content.secondaryText = value.detail
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        content.textProperties.color = value.enabled ? .label : .secondaryLabel
        cell.contentConfiguration = content
        cell.accessoryType = value.isOn ? .checkmark : .none
        cell.selectionStyle = value.enabled ? .default : .none
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = value.title + "，" + value.detail
        cell.accessibilityValue = value.isOn ? "已启用" : "未启用"
        cell.accessibilityTraits = value.enabled ? .button : [.button, .notEnabled]
    }

    @objc private dynamic func reload() {
        guard !writing else { return }
        task?.cancel()
        busy = true
        updateRows()
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await readBack()
            } catch {
                guard !Task.isCancelled else { return }
                // 读失败不允许拿旧状态继续写。
                projectID = nil
                presentNotice(title: "无法读取代码保护", message: error.readableMessage)
            }
            guard !Task.isCancelled else { return }
            busy = false
            updateRows()
        }
    }

    private func readBack() async throws {
        let project = try await DistributionProject.resolve(named: projectName)
        try Task.checkCancellation()
        guard project.method == .description else { throw ApelinError(.badRequest, "此项目由自己的脚本构建，不支持这些设置。") }
        projectID = project.id
        members = project.obfuscationMembers[configuration.rawValue] ?? [:]
        reflectionLevel = project.reflectionLevels[configuration.rawValue] ?? "full"
    }

    @objc private dynamic func write(_ name: String, enabled: Bool) {
        guard !busy, let projectID else { return }
        task?.cancel()
        busy = true
        writing = true
        updateRows()
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                writing = false
                busy = false
                updateRows()
            }
            do {
                _ = try await ApelinService.app.projectConfigureObfuscation(
                    .init(projectID: projectID, configuration: configuration, members: [name: enabled]),
                )
                try await readBack()
            } catch {
                guard !Task.isCancelled else { return }
                self.projectID = nil
                presentNotice(title: "无法更新代码保护", message: error.readableMessage)
            }
        }
    }
}
