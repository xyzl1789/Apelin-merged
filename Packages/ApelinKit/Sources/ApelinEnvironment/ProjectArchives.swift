import ApelinCore
import ApelinProtocol
import Darwin
import Foundation

/// 只在任务暂存区完整解压，成功后以独占重命名发布到项目的新文件夹。
struct ProjectArchives: Sendable {
    let layout: EnvironmentLayout
    var extractor = ArchiveExtractor(limits: .init(maximumBytes: 2 << 30, maximumEntries: 100_000))

    struct Prepared: Sendable {
        var root: URL
        var archive: String
        var destination: [String]
    }

    func prepare(_ request: ArchiveExtractRequest) throws -> Prepared {
        let projects = ProjectLocator(layout: layout)
        let workspace = try projects.workspace(request.projectID)
        let archive = try workspace.root.appendingPathComponent(projects.checkRelative(request.path, in: workspace)).path
        var metadata = stat()
        guard stat(archive, &metadata) == 0 else { throw ApelinError(.notFound, "\(request.path) 不存在") }
        guard metadata.st_mode & S_IFMT == S_IFREG else { throw ApelinError(.badRequest, "\(request.path) 不是普通文件") }

        let destination = try CanonicalPath.components(projects.checkRelative(request.destination, in: workspace)).map(String.init)
        guard !destination.isEmpty, !Self.isGitDirectory(destination) else {
            throw ApelinError(.badRequest, "\(request.destination) 不能用作解压目标文件夹")
        }
        guard lstat(workspace.root.appendingPathComponent(destination.joined(separator: "/")).path, &metadata) != 0 else {
            throw ApelinError(.conflict, "\(request.destination) 已存在，请指定新文件夹")
        }
        return Prepared(root: workspace.root, archive: archive, destination: destination)
    }

    func run(_ prepared: Prepared, staging: URL, reporter: TaskReporter) throws -> ArchiveExtractResult {
        let unpacked = staging.appendingPathComponent("unpacked", isDirectory: true)
        guard mkdir(unpacked.path, 0o755) == 0 else { throw ArchiveExtractor.posix("创建解压暂存文件夹") }
        var skipped = 0
        let extracted = try extractor.extract(.path(prepared.archive), into: unpacked, reporter: reporter) { entry in
            // 不导入仓库钩子、配置或指针文件，避免附件扩大执行权限。
            guard Self.isGitDirectory(entry) else { return false }
            skipped += 1
            return true
        }
        guard extracted > 0 else { throw ApelinError(.badRequest, "归档中没有可解压的文件") }
        try reporter.checkCancelled()
        let parent = try extractor.makeDirectories(Array(prepared.destination.dropLast()), under: prepared.root)
        let target = parent.appendingPathComponent(prepared.destination[prepared.destination.count - 1], isDirectory: true)
        guard renamex_np(unpacked.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            throw ArchiveExtractor.posix("发布解压文件夹 \(prepared.destination.joined(separator: "/"))")
        }
        return ArchiveExtractResult(extracted: extracted, skipped: skipped)
    }

    private static func isGitDirectory(_ components: [String]) -> Bool {
        components.contains { $0.lowercased() == ".git" }
    }
}
