import ApelinAgent
import ApelinProtocol
import Foundation

public extension ChannelHostBackend {
    /// 宿主按已登记的会话校验归属，完整读取环境任务后才报告成功。
    func extractArchive(path: String, destination: String) async throws -> ArchiveExtractResult {
        let handle: TaskHandle
        do {
            handle = try await service.archiveExtract(ArchiveExtractRequest(
                projectID: project.id, path: path, destination: destination,
            ))
        } catch let error as ApelinError {
            throw EnvironmentToolFailure(message: "未解压任何文件：\(error.message)")
        }
        var result: ArchiveExtractResult?
        let end = try await read(handle) { event in
            if event.kind == "result", let payload = event.payload {
                result = try payload.decode(ArchiveExtractResult.self)
            }
        }
        guard end.state == .succeeded, let result else {
            throw EnvironmentToolFailure(message: "解压未成功：\(end.message ?? end.state.rawValue)")
        }
        return result
    }
}
