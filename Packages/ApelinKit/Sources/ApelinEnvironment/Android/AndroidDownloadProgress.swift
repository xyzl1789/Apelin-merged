import ApelinCore
import ApelinProtocol
import Foundation

/// 显式持有 URLSession 的下载委托，持续上报大归档的已下载字节；不把归档读入内存。
final class AndroidDownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let reporter: TaskReporter
    private let detail: String
    private let temporaryURL: URL
    private let throttle = ProgressThrottle()
    private let lock = PthreadLock()
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var resultURL: URL?
    private var failure: Error?
    private var finished = false
    private var lastCompleted: Int64 = 0
    private var lastTotal: Int64?

    init(reporter: TaskReporter, detail: String, temporaryURL: URL) {
        self.reporter = reporter
        self.detail = detail
        self.temporaryURL = temporaryURL
    }

    static func download(
        _ request: URLRequest,
        to temporaryURL: URL,
        reporter: TaskReporter
    ) async throws -> (URL, URLResponse) {
        let delegate = AndroidDownloadProgress(
            reporter: reporter,
            detail: request.url?.lastPathComponent ?? "download",
            temporaryURL: temporaryURL
        )
        return try await withTaskCancellationHandler {
            try await delegate.start(request)
        } onCancel: {
            delegate.cancel()
        }
    }

    private func start(_ request: URLRequest) async throws -> (URL, URLResponse) {
        reporter.progress("downloading", completed: 0, total: nil, detail: detail)
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                self.continuation = continuation
                let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
                self.session = session
                let task = session.downloadTask(with: request)
                self.task = task
                task.resume()
            }
        }
    }

    private func cancel() {
        lock.withLock { task?.cancel() }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if reporter.isCancelled {
            downloadTask.cancel()
            return
        }
        lastCompleted = totalBytesWritten
        lastTotal = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        guard throttle.shouldEmit(force: totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite) else { return }
        reporter.progress(
            "downloading", completed: totalBytesWritten,
            total: totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil,
            detail: detail
        )
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard !reporter.isCancelled else {
            failure = ApelinError(.cancelled, "cancelled")
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: temporaryURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? FileManager.default.removeItem(at: temporaryURL)
            try FileManager.default.moveItem(at: location, to: temporaryURL)
            if let expected = downloadTask.response?.expectedContentLength, expected > 0 {
                lastCompleted = max(lastCompleted, expected)
                lastTotal = expected
            }
            resultURL = temporaryURL
            reporter.progress(
                "downloading", completed: lastCompleted,
                total: lastTotal,
                detail: detail
            )
        } catch {
            failure = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result: Result<(URL, URLResponse), Error>
        if let error {
            result = .failure(error)
        } else if let failure {
            result = .failure(failure)
        } else if let resultURL, let response = task.response {
            result = .success((resultURL, response))
        } else {
            result = .failure(URLError(.cannotDecodeContentData))
        }
        finish(result)
    }

    private func finish(_ result: Result<(URL, URLResponse), Error>) {
        let continuation: CheckedContinuation<(URL, URLResponse), Error>? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        if case .failure = result {
            try? FileManager.default.removeItem(at: temporaryURL)
        }
        session?.finishTasksAndInvalidate()
        continuation?.resume(with: result)
    }
}
