import Foundation

/// 菜单、发送与记录显示共用的纯文本规则；不会执行命令或改变草稿。
enum ComposerCommandParser {
    struct Match: Equatable {
        let name: String
        let nameRange: NSRange
        let arguments: String
    }

    /// names 已按应用动作、技能、插件的优先级排列；未知斜杠词仍是普通文本。
    static func leading(in text: String, names: [String]) -> Match? {
        guard text.hasPrefix("/") else { return nil }
        let body = text.dropFirst()
        let end = body.firstIndex(where: { $0.isWhitespace }) ?? body.endIndex
        let typed = String(body[..<end])
        guard !typed.isEmpty, let name = names.first(where: { $0.lowercased() == typed.lowercased() }) else { return nil }
        return Match(name: name, nameRange: NSRange(location: 0, length: 1 + typed.utf16.count),
                     arguments: String(body[end...]).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 只替换开头命令词，不丢弃已输入的参数；末尾空格为继续输入预留光标位置。
    static func applying(name: String, to text: String) -> String {
        guard text.hasPrefix("/") else { return "/" + name + " " }
        let body = text.dropFirst()
        let end = body.firstIndex(where: { $0.isWhitespace }) ?? body.endIndex
        let tail = String(body[end...])
        return "/" + name + (tail.isEmpty ? " " : tail)
    }
}
