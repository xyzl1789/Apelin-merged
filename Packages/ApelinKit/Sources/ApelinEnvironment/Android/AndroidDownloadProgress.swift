import Foundation

/// URLSession 将大归档直接写入临时文件；只上报计数，不把镜像整包读入内存。
final class AndroidDownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let reporter: TaskReporter
    private let detail: String
    private let throttle = ProgressThrottle()
    private var lastCompleted: Int64 = 0
    private var lastTotal: Int64?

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
        lastCompleted = totalBytesWritten
        lastTotal = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        guard throttle.shouldEmit(force: totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite) else { return }
        reporter.progress(
            "downloading", completed: totalBytesWritten,
            total: totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil,
            detail: detail
        )
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // async download(for:delegate:) 返回临时 URL；调用方验证 HTTP 后才移动它。
        // 某些 iOS 网络栈在完成回调前不会再发最后一个 didWriteData，补发
        // 一次最终值，确保任务页不会停在“—”。
        reporter.progress("downloading", completed: lastCompleted, total: lastTotal, detail: detail)
    }
}
