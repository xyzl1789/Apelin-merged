import ApelinProtocol
import Foundation

/// 搜索时展开的正文及其 UTF-16 区间。保留链接标题，代码围栏中的原文不做链接解析。
enum ChatSearchMatcher {
    static func ranges(of query: String, in text: String) -> [NSRange] {
        guard !query.isEmpty, !text.isEmpty else { return [] }
        let source = text as NSString
        var result: [NSRange] = []
        var cursor = 0
        while cursor < source.length {
            if result.count.isMultiple(of: 256), Task.isCancelled { return [] }
            let range = source.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                                     range: NSRange(location: cursor, length: source.length - cursor))
            guard range.location != NSNotFound, range.length > 0 else { break }
            result.append(range)
            cursor = NSMaxRange(range)
        }
        return result
    }

    static func body(of message: ChatMessage) -> String? {
        guard !message.isRemoved, !message.isQueued, message.pluginCard == nil, !message.text.isEmpty else { return nil }
        switch message.role {
        case .user, .compaction: return message.text
        case .assistant: return markdown(message.originalReply ?? message.text)
        default: return nil
        }
    }

    /// 用系统的行内解析器去掉隐藏链接目标和强调标记。保留表格换行与单元格分隔符，
    /// 在搜索时用这一份可换行的文字展示命中，不让嵌入视图吞掉区间。
    static func markdown(_ source: String) -> String {
        guard source.contains(where: { "[`~*_<&\\".contains($0) }) else { return source }
        func inline(_ text: String) -> String {
            guard !text.isEmpty else { return "" }
            let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            guard let value = try? AttributedString(markdown: text, options: options) else { return text }
            return String(value.characters)
        }
        guard source.contains("```") || source.contains("~~~") else { return inline(source) }
        var fence: (marker: Character, length: Int)?
        var lines: [String] = []
        var blocks: [String] = []
        for line in source.components(separatedBy: .newlines) {
            let start = line.drop(while: { $0 == " " || $0 == "\t" })
            if let marker = start.first, marker == "`" || marker == "~" {
                let length = start.prefix(while: { $0 == marker }).count
                if let open = fence, marker == open.marker, length >= open.length,
                   start.dropFirst(length).allSatisfy(\.isWhitespace) {
                    blocks.append(lines.joined(separator: "\n"))
                    lines.removeAll(keepingCapacity: true)
                    fence = nil
                    continue
                }
                if fence == nil, length >= 3 {
                    if !lines.isEmpty { blocks.append(inline(lines.joined(separator: "\n"))) }
                    lines.removeAll(keepingCapacity: true)
                    fence = (marker, length)
                    continue
                }
            }
            lines.append(line)
        }
        let last = lines.joined(separator: "\n")
        if !last.isEmpty { blocks.append(fence == nil ? inline(last) : last) }
        return blocks.joined(separator: "\n")
    }
}

/// 只为有命中的消息保留一份正文和一组区间。步进按累计位置二分，不随命中总数重建字典。
struct ChatSearchResults: Sendable {
    struct Match: Equatable, Sendable {
        let messageID: UUID
        let anchor: UUID?
        let occurrence: Int
        let range: NSRange
    }

    /// 只随列表当前窗口存在。每次移动只改变原行和目标行的 current。
    struct Highlight: Hashable, Sendable {
        let text: String
        let ranges: [NSRange]
        let current: NSRange?
    }

    func highlight(for row: ChatMessage, current: Match?, streaming: Bool = false) -> Highlight? {
        guard let group = groups[row.id], !row.isRemoved, !row.isQueued, row.pluginCard == nil else { return nil }
        let source = row.originalReply ?? row.text
        // 流式追加期间，命中行随后台解析结果分批更新。编辑、撤回和重写不能借用原区间。
        if source != group.source {
            guard streaming, row.isReply, source.utf8.starts(with: group.source.utf8) else { return nil }
        }
        let selected = current?.messageID == row.id ? current?.range : nil
        return Highlight(text: group.body, ranges: group.ranges, current: selected)
    }

    struct Group: Sendable {
        let source: String
        let body: String
        let ranges: [NSRange]
        let anchor: UUID?
        let start: Int
    }

    let revision: Int
    let turnCount: Int
    private var liveStart = 0
    private(set) var eventCount: Int
    private(set) var groups: [UUID: Group] = [:]
    private var order: [UUID] = []
    private(set) var count = 0

    init(index: ChatHistory.Index) {
        revision = index.revision
        turnCount = index.turnCount
        eventCount = index.count
    }

    func match(at position: Int) -> Match? {
        guard position >= 0, position < count else { return nil }
        var low = 0, high = order.count
        while low < high {
            let middle = (low + high) / 2
            let id = order[middle]
            guard let group = groups[id] else { return nil }
            let occurrence = position - group.start
            if occurrence < 0 { high = middle }
            else if occurrence >= group.ranges.count { low = middle + 1 }
            else { return Match(messageID: id, anchor: group.anchor, occurrence: occurrence, range: group.ranges[occurrence]) }
        }
        return nil
    }

    func position(of match: Match) -> Int? {
        guard let group = groups[match.messageID], group.ranges.indices.contains(match.occurrence),
              group.ranges[match.occurrence] == match.range else { return nil }
        return group.start + match.occurrence
    }

    /// 历史不重叠地分批折叠，尾页取实时转录。用所在轮的提问跳页，
    /// 这样摘要、没有 turnMessageID 的协作消息和助手回复也能定位。
    static func scan(_ query: String, index: ChatHistory.Index, events: [TaskEvent], live: [ChatMessage]) -> Self? {
        guard !query.isEmpty, events.count == index.count else { return nil }
        var result = Self(index: index)
        let tail = index.latest()
        var lower = 0
        while lower < tail.lowerBound {
            guard !Task.isCancelled else { return nil }
            let upper = min(lower + ChatHistory.turns, tail.lowerBound)
            let rows = index.page(lower ..< upper, in: events, conversationTitle: { _ in nil }, attachment: { _ in nil })
            result.add(rows, index: index, query: query)
            lower = upper
        }
        result.liveStart = result.order.count
        result.add(live, index: index, query: query)
        return Task.isCancelled ? nil : result
    }

    func replacingTail(_ live: [ChatMessage], index: ChatHistory.Index, query: String) -> Self {
        var next = self
        while next.order.count > liveStart, let id = next.order.popLast(), let group = next.groups.removeValue(forKey: id) {
            next.count -= group.ranges.count
        }
        next.eventCount = index.count
        next.add(live, index: index, query: query)
        return next
    }

    private mutating func add(_ rows: [ChatMessage], index: ChatHistory.Index, query: String) {
        var anchor = rows.first { $0.role == .user && index.positions[$0.id] != nil }?.id
        for row in rows {
            if Task.isCancelled { return }
            if row.role == .user, index.positions[row.id] != nil { anchor = row.id }
            guard groups[row.id] == nil, let body = ChatSearchMatcher.body(of: row) else { continue }
            let ranges = ChatSearchMatcher.ranges(of: query, in: body)
            guard !ranges.isEmpty else { continue }
            groups[row.id] = Group(source: row.originalReply ?? row.text, body: body, ranges: ranges,
                                   anchor: anchor, start: count)
            order.append(row.id)
            count += ranges.count
        }
    }
}
