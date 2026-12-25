@testable import ApelinAgent
import Foundation
import Testing

struct WorkflowSnapshotTests {
    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    @Test func frozenReviewAndCompatibility() throws {
        let fm = FileManager.default
        let root = try temporaryRoot()
        defer { try? fm.removeItem(at: root) }
        func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: root.appendingPathComponent(path)) }
        try write("source.swift", "same\nold\n")
        try write("gone.m", "removed")
        let base = try WorkflowSnapshot.capture(root: root)
        try fm.removeItem(at: root.appendingPathComponent("gone.m"))
        try write("source.swift", "same\nreplacement\n")
        try write("empty.h", "")
        try write("Secrets.swift", "hidden")
        try write("binary.c", "hidden\0")
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link.swift").path, withDestinationPath: "Secrets.swift")
        let snapshot = try WorkflowSnapshot.capture(root: root)
        let frozen = try JSONDecoder().decode(WorkflowSnapshot.self, from: JSONEncoder().encode(snapshot))
        let batches = try frozen.reviewBatches(since: base)
        #expect(batches.count == 1)
        #expect(!batches[0].isEmpty)
        #expect(batches[0].contains("Excluded entries"))
        let replay = try frozen.reviewBatches(since: base)
        #expect(batches == replay)
        #expect(batches.allSatisfy { !$0.isEmpty && $0.utf8.count <= 65536 })
        let review = try frozen.reviewText(since: base)
        for term in ["added", "deleted", "removed", "replacement", "Excluded entries", "1-based LF", "\"line\":\"2\""] {
            #expect(review.contains(term))
        }
        #expect(!review.contains("\"new\":\"hidden"))
        #expect(!review.contains("Secrets.swift"))
        #expect(!review.contains("link.swift"))
        #expect(!review.contains("binary.c"))
    }

    @Test func batchesLargeReviewAndSplitHugeSingleLine() throws {
        let fm = FileManager.default
        let root = try temporaryRoot()
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("large.swift")
        try Data("before".utf8).write(to: file)
        let baseline = try WorkflowSnapshot.capture(root: root)
        let giant = String(repeating: "é", count: 120_000)
        try Data(giant.utf8).write(to: file)
        for i in 0 ..< 8 { try Data(String(repeating: "x", count: 200_000).utf8).write(to: root.appendingPathComponent("file\(i).swift")) }
        let changed = try WorkflowSnapshot.capture(root: root)
        let batches = try changed.reviewBatches(since: baseline)
        #expect(batches.count > 1)
        #expect(batches.allSatisfy { !$0.isEmpty && $0.utf8.count <= 65536 })
        #expect(batches.joined().contains("continued part"))
        #expect(try changed.reviewBatches(since: baseline) == batches)
        #expect(try changed.reviewText(since: baseline).contains("snapshot"))
    }

    @Test func configurationAndSensitiveChangesAffectFingerprintButNeverExposeContents() throws {
        let fm = FileManager.default
        let root = try temporaryRoot()
        defer { try? fm.removeItem(at: root) }
        let config = root.appendingPathComponent("Project.xcconfig")
        let secret = root.appendingPathComponent("api_token.swift")
        try Data("SETTING = one\n".utf8).write(to: config)
        try Data("alpha-secret-value".utf8).write(to: secret)
        let first = try WorkflowSnapshot.capture(root: root)
        try Data("SETTING = second\n".utf8).write(to: config)
        let second = try WorkflowSnapshot.capture(root: root)
        #expect(first.version != second.version)
        let configReview = try second.reviewText(since: first)
        #expect(!configReview.contains("Project.xcconfig"))
        #expect(!configReview.contains("SETTING = second"))
        try Data("different-sensitive-value".utf8).write(to: secret)
        let third = try WorkflowSnapshot.capture(root: root)
        #expect(second.version != third.version)
        let secretReview = try third.reviewText(since: second)
        #expect(!secretReview.contains("api_token.swift"))
        #expect(!secretReview.contains("different-sensitive-value"))
    }
}
