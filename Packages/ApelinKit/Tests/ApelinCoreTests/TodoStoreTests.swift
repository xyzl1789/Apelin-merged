import ApelinCore
import Foundation
import XCTest

final class TodoStoreTests: XCTestCase {
    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("todo-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func testMissingFileIsEmptyAndListsRoundTrip() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TodoStore(root: root)
        XCTAssertEqual(try store.readList(for: "first"), TodoList())

        let first = TodoList(items: [TodoRecord(title: "检查实现", status: .inProgress, sessionID: "first")])
        let second = TodoList(items: [TodoRecord(title: "保留另一会话", status: .pending, sessionID: "second")])
        try store.write(first, for: "first")
        try store.write(second, for: "second")
        XCTAssertEqual(try store.readList(for: "first"), first)
        XCTAssertEqual(try store.readList(for: "second"), second)
    }

    func testUnreadableFileIsNotReplacedByAnEmptyStore() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Todos.json")
        let original = Data("{broken".utf8)
        try original.write(to: file)
        let store = TodoStore(root: root)

        XCTAssertThrowsError(try store.readList(for: "first"))
        XCTAssertThrowsError(try store.write(TodoList(items: [
            TodoRecord(title: "不可覆盖损坏存储", status: .pending, sessionID: "first"),
        ]), for: "first"))
        XCTAssertThrowsError(try store.setStatus(.completed, of: "missing", for: "first"))
        XCTAssertThrowsError(try store.remove(for: "first"))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }
}
