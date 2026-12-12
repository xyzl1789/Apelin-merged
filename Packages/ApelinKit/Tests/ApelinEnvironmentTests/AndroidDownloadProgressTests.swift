@testable import ApelinEnvironment
import ApelinCore
import Foundation
import XCTest

final class AndroidDownloadProgressTests: XCTestCase {
    func testReportsInitialBytesAndFinalDownloadSize() throws {
        let root = try scratchDirectory("android-download-progress")
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("archive.zip")
        let log = EventLog()
        let reporter = log.reporter
        let delegate = AndroidDownloadProgress(
            reporter: reporter,
            detail: "archive.zip",
            temporaryURL: destination
        )
        let session = URLSession(configuration: .ephemeral)
        let task = session.downloadTask(with: URL(string: "https://example.invalid/archive.zip")!)
        delegate.urlSession(
            session,
            downloadTask: task,
            didWriteData: 4,
            totalBytesWritten: 4,
            totalBytesExpectedToWrite: 10
        )
        delegate.urlSession(
            session,
            downloadTask: task,
            didWriteData: 6,
            totalBytesWritten: 10,
            totalBytesExpectedToWrite: 10
        )
        let source = root.appendingPathComponent("source")
        try Data(repeating: 0x41, count: 10).write(to: source)
        delegate.urlSession(session, downloadTask: task, didFinishDownloadingTo: source)

        let progress = log.events.compactMap { kind, payload -> (Int64, Int64?)? in
            guard kind == "progress", payload?["stage"]?.stringValue == "downloading" else { return nil }
            return (Int64(payload?["completed"]?.doubleValue ?? -1), payload?["total"]?.doubleValue.map(Int64.init))
        }
        XCTAssertGreaterThanOrEqual(progress.count, 2)
        XCTAssertEqual(progress.first?.0, 4)
        XCTAssertEqual(progress.last?.0, 10)
        XCTAssertEqual(progress.last?.1, 10)
        XCTAssertEqual(try Data(contentsOf: destination).count, 10)
    }

    func testCancellationDoesNotMoveFinishedLocation() throws {
        let root = try scratchDirectory("android-download-cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("archive.zip")
        let source = root.appendingPathComponent("source")
        try Data(repeating: 0x42, count: 3).write(to: source)
        let flag = CancellationFlag()
        let reporter = TaskReporter(cancellation: flag) { _, _ in }
        let delegate = AndroidDownloadProgress(
            reporter: reporter,
            detail: "archive.zip",
            temporaryURL: destination
        )
        flag.cancel()
        let session = URLSession(configuration: .ephemeral)
        let task = session.downloadTask(with: URL(string: "https://example.invalid/archive.zip")!)
        delegate.urlSession(session, downloadTask: task, didFinishDownloadingTo: source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testNonSuccessfulResponseRemovesTemporaryArchive() throws {
        let root = try scratchDirectory("android-download-http-error")
        defer { try? FileManager.default.removeItem(at: root) }
        let temporary = root.appendingPathComponent("download.partial")
        try Data("partial".utf8).write(to: temporary)
        let response = HTTPURLResponse(
            url: URL(string: "https://example.invalid/archive.zip")!,
            statusCode: 404,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        XCTAssertThrowsError(
            try AndroidEnvironmentService.validateDownloadedResponse(
                response,
                downloadedURL: temporary,
                sourceURL: response.url!
            )
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
    }

    func testCatalogDownloadSizesArePositiveForAllAndroidComponents() throws {
        let home = try TemporaryHome(self)
        let items = AndroidEnvironmentService(layout: home.layout).catalog().items
        XCTAssertFalse(items.isEmpty)
        XCTAssertTrue(items.allSatisfy { $0.downloadBytes > 0 })
        XCTAssertTrue(items.contains { $0.id == "ndk-27.3.13750724" })
    }
}
