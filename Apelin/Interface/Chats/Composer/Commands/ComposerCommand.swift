import ApelinProtocol
import Foundation
import UIKit

/// 命令来源只决定发送分派；命令名和高亮本身不授予任何执行权限。
enum ComposerCommandKind: Equatable, Sendable {
    case action
    case skill
    case plugin
}

struct ComposerCommand: Equatable, Sendable, Identifiable {
    var name: String
    var summary: String
    var kind: ComposerCommandKind
    var acceptsArguments: Bool
    var id: String { name }
    var display: String { "/" + name }
}

protocol ComposerActionCommand {
    var name: String { get }
    var summary: String { get }
    var acceptsArguments: Bool { get }
    func run(arguments: String, in context: ComposerCommandContext)
}

protocol ComposerCommandContext: AnyObject {
    func compactConversation()
    func showUsage()
    func send(prompt: String)
    func fillComposer(with text: String)
}

/// 每个输入框拥有自己的技能表，避免跨会话／窗口沿用另一页的技能名单。
/// 三个读取入口使用相同解析器；插件描述始终取当前有效的隔离实例快照。
@MainActor
final class ComposerCommandTable {
    struct Named {
        let command: ComposerCommand
        let nameRange: NSRange
        let arguments: String
        let plugin: PluginSlashCommandItem?
    }
    private var actions: [String: ComposerActionCommand] = [:]
    private var skills: [String: AgentSkill] = [:]

    init(actions: [ComposerActionCommand]) {
        for action in actions { self.actions[action.name.lowercased()] = action }
    }

    func setSkills(_ listed: [AgentSkill]) {
        skills = Dictionary(listed.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
    }

    func action(named name: String) -> ComposerActionCommand? { actions[name.lowercased()] }

    func matching(_ query: String) -> [ComposerCommand] {
        let lowered = query.lowercased()
        var seen = Set<String>()
        var result: [ComposerCommand] = []
        func add(_ name: String, _ summary: String, _ kind: ComposerCommandKind, _ acceptsArguments: Bool) {
            guard name.lowercased().hasPrefix(lowered), seen.insert(name.lowercased()).inserted else { return }
            result.append(ComposerCommand(name: name, summary: summary, kind: kind, acceptsArguments: acceptsArguments))
        }
        for action in actions.values.sorted(by: { $0.name < $1.name }) {
            add(action.name, action.summary, .action, action.acceptsArguments)
        }
        for skill in skills.values.sorted(by: { $0.name < $1.name }) {
            add(skill.name, skill.description, .skill, true)
        }
        for plugin in LurosPluginUISlotManager.shared.snapshot.commands.sorted(by: { $0.name < $1.name }) {
            add(plugin.name, plugin.description.isEmpty ? plugin.pluginID : plugin.description, .plugin, true)
        }
        return result
    }

    func leading(in text: String) -> Named? {
        let rows = matching("")
        guard let match = ComposerCommandParser.leading(in: text, names: rows.map(\.name)),
              let command = rows.first(where: { $0.name == match.name }) else { return nil }
        let plugin = command.kind == .plugin
            ? LurosPluginUISlotManager.shared.snapshot.commands.first(where: { $0.name.lowercased() == match.name.lowercased() }) : nil
        guard command.kind != .plugin || plugin != nil else { return nil }
        return Named(command: command, nameRange: match.nameRange, arguments: match.arguments, plugin: plugin)
    }
}

/// iOS 16 及以上均用系统蓝；字号跟随正文，只加重命令名而非参数。
enum ComposerCommandStyle {
    static var color: UIColor { .systemBlue }
    static func attributes(font: UIFont) -> [NSAttributedString.Key: Any] {
        let descriptor = font.fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold]
        ])
        return [.font: UIFont(descriptor: descriptor, size: 0), .foregroundColor: color]
    }
}
