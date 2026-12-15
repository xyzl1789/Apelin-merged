import ApelinCore
import Foundation

@main
struct ChatTodoReaderCheck {
    static func main() async throws {
        guard let basePath = ProcessInfo.processInfo.environment["APELIN_CHAT_REFRESH_TEST_ROOT"] else {
            preconditionFailure("测试脚本必须指定项目内的隔离目录")
        }
        let root = URL(fileURLWithPath: basePath, isDirectory: true)
            .appendingPathComponent("chat-todo-check-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TodoStore(root: root)
        let first = TodoList(items: [TodoRecord(id: "a", title: "会话甲", status: .inProgress, sessionID: "first")])
        let second = TodoList(items: [TodoRecord(id: "b", title: "会话乙", status: .pending, sessionID: "second")])
        try store.write(first, for: "first")
        try store.write(second, for: "second")
        let reader = ChatTodoReader(root: root)
        let loadedFirst = try await reader.list(for: "first")
        let loadedSecond = try await reader.list(for: "second")
        let firstAgain = try await reader.list(for: "first")
        precondition(loadedFirst == first && loadedSecond == second && firstAgain == first, "切换会话不能串用同一文件中的其他列表")

        var updated = first
        updated.items[0].status = .completed
        try store.write(updated, for: "first")
        let fresh = try await reader.list(for: "first")
        precondition(fresh == updated, "原子替换待办文件后必须失效旧缓存")
        let file = root.appendingPathComponent("Todos.json")
        try Data([0x7b]).write(to: file, options: .atomic)
        do {
            _ = try await reader.list(for: "first")
            preconditionFailure("损坏文件必须抛错，不能伪装成空列表或成功缓存")
        } catch is DecodingError {}
        try FileManager.default.removeItem(at: file)
        try store.write(second, for: "second")
        let recovered = try await reader.list(for: "second")
        let absent = try await reader.list(for: "first")
        precondition(recovered == second && absent.items.isEmpty, "失败后的下一次成功读取应恢复，已删除列表不能复用旧缓存")

        // 访问超过缓存上限的会话，不应影响再次读取真实存在的列表。
        for index in 0..<12 { _ = try await reader.list(for: "empty-\(index)") }
        let afterEviction = try await reader.list(for: "second")
        precondition(afterEviction == second)
        print("通过：后台待办会话隔离、文件替换失效、读取失败、恢复和缓存淘汰")
    }
}
