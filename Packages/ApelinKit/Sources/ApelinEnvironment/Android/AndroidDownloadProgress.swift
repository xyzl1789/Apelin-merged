import Foundation

/// URLSession 将大归档直接写入临时文件；只上报计数，不把镜像整包读入内存。
final class AndroidDownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let reporter: TaskReporter
    private let detail: String
    private let throttle = ProgressThrottle()

    init(reporter: TaskReporter, detail: String) {
        self.reporter = reporter
        self.detail = detail
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if reporter.isCancelled { downloadTask.cancel(); return }
        guard throttle.shouldEmit(force: totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite) else { return }
        reporter.progress(
            "downloading", completed: totalBytesWritten,
            total: totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil,
            detail: detail
        )
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // async download(for:delegate:) 返回临时 URL；调用方验证 HTTP 后才移动它。
    }
}
