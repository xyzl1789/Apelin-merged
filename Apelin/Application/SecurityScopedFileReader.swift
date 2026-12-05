import Foundation

/// 通过文件提供者协调读取原始 URL；不推测云占位文件对应的系统路径。
enum SecurityScopedFileReader {
    /// coordinator 只在读取任务中使用，cancel() 按系统契约允许跨线程调用。
    private final class ReadCoordination: @unchecked Sendable {
        let coordinator = NSFileCoordinator()
    }

    static func coordinateRead<T: Sendable>(
        at url: URL,
        _ body: @escaping @Sendable (URL) throws -> T,
    ) async throws -> T {
        try Task.checkCancellation()
        let coordination = ReadCoordination()
        let read = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            var coordinationError: NSError?
            var result: Result<T, Error>?
            coordination.coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { local in
                result = Result {
                    try Task.checkCancellation()
                    return try body(local)
                }
            }
            try Task.checkCancellation()
            if let coordinationError { throw coordinationError }
            guard let result else { throw CocoaError(.fileReadUnknown) }
            return try result.get()
        }
        return try await withTaskCancellationHandler {
            try await read.value
        } onCancel: {
            read.cancel()
            coordination.coordinator.cancel()
        }
    }
}
