import ApelinProtocol
import Foundation

/// Where a conversation's fold starts. A conversation can hold a hundred
/// thousand events — megabytes of them — and reading all of it to show the
/// last few turns is what made opening a long one take a while. The fold
/// starts at the last turns, and each answer the reader asks for folds in
/// another page of the ones before.
///
/// The window always begins on a prompt, so a turn is never cut in half: the
/// rows of every turn after it are whole.
enum ChatHistory {
    /// Turns kept when a conversation is opened.
    static let turns = 20
    /// Turns folded in each time the reader loads earlier ones.
    static let step = 20

    /// 宿主报告由结构字段识别，不依赖正文，也不把普通协作消息当报告。
    static func isAutomaticReport(_ event: TaskEvent) -> Bool {
        guard event.kind == "prompt",
              let sender = event.payload?["from"]?.stringValue, !sender.isEmpty,
              case .array? = event.payload?["reports"]
        else { return false }
        return true
    }

    /// 分页从非自动报告的请求开始，避免从同次交付中途截断。
    static func start(of events: [TaskEvent], keeping turns: Int) -> Int {
        guard turns > 0 else { return 0 }
        var seen = 0
        var index = events.count - 1
        while index >= 0 {
            if events[index].kind == "prompt", !isAutomaticReport(events[index]) {
                seen += 1
                if seen >= turns {
                    return index
                }
            }
            index -= 1
        }
        return 0
    }
}
