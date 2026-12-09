import ApelinCore
import ApelinProtocol
import CryptoKit
import Darwin
import Foundation

/// 仅描述新 JS 宿主内的内容与代次，不读取或转换旧 Plugins 授权。
final class PluginAgentHostIdentity: @unchecked Sendable {
    private let lock = NSLock()
    private var record: InstalledPluginRecord
    private let loadedContentDigest: String?
    let entrySource: String?
    private var binding: PluginAgentHostBinding?
    private var retired = false

    init(record: InstalledPluginRecord) {
        self.record = record
        let captured = try? PluginAgentHostContent.capture(record)
        self.loadedContentDigest = captured?.digest
        self.entrySource = captured?.entrySource
        self.binding = captured.flatMap { Self.makeBinding(record, loadedContentDigest: $0.digest) }
    }

    private static func makeBinding(_ record: InstalledPluginRecord, loadedContentDigest: String) -> PluginAgentHostBinding? {
        guard let digest = try? PluginAgentHostContent.bindingDigest(record, sourceDigest: loadedContentDigest) else { return nil }
        return PluginAgentHostBinding(pluginID: record.manifest.id, version: record.manifest.version,
                                      contentDigest: digest, instanceID: UUID())
    }

    func snapshot() -> (InstalledPluginRecord, PluginAgentHostBinding)? {
        lock.lock()
        defer { lock.unlock() }
        guard !retired, let binding else { return nil }
        return (record, binding)
    }

    func matches(_ expected: PluginAgentHostBinding) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !retired && binding == expected
    }

    func configurationMatches(_ config: [String: JSONValue]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return record.config == config
    }

    /// 配置落盘至 JS 回调之间先撤下身份；回调应用新值后再生成新票据。
    func invalidate() {
        lock.lock()
        binding = nil
        lock.unlock()
    }

    func applyConfiguration(_ config: [String: JSONValue]) {
        lock.lock()
        defer { lock.unlock() }
        guard !retired, let loadedContentDigest else { return }
        record.config = config
        binding = Self.makeBinding(record, loadedContentDigest: loadedContentDigest)
    }

    /// 新增／替换工具、钩子或桌宠动作同样使已发布的目录过期。
    func rotateMembers() {
        lock.lock()
        defer { lock.unlock() }
        guard !retired, let old = binding else { return }
        binding = PluginAgentHostBinding(pluginID: old.pluginID, version: old.version,
                                         contentDigest: old.contentDigest, instanceID: UUID())
    }

    func retire() {
        lock.lock()
        retired = true
        binding = nil
        lock.unlock()
    }
}

/// 摘要覆盖清单、所有插件资源与配置；运行日志及插件私有 KV 存储不构成代码版本。
/// 每级 openat 都拒绝链接，文件只流式读取；目录根的路径不进入摘要或持久化记录。
enum PluginAgentHostContent {
    private static let maximumBytes = 16 * 1024 * 1024
    private static let maximumEntries = 2048

    static func bindingDigest(_ record: InstalledPluginRecord, sourceDigest: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var hash = SHA256()
        hash.update(data: Data("JSHostBinding-v1\0".utf8))
        hash.update(data: Data(sourceDigest.utf8))
        hash.update(data: Data([0]))
        hash.update(data: try encoder.encode(record.config))
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func digest(_ record: InstalledPluginRecord) throws -> String {
        try bindingDigest(record, sourceDigest: sourceDigest(record))
    }

    struct Captured {
        let digest: String
        let entrySource: String?
    }

    static func sourceDigest(_ record: InstalledPluginRecord) throws -> String {
        try capture(record).digest
    }

    static func capture(_ record: InstalledPluginRecord) throws -> Captured {
        let entryPath = record.manifest.main ?? "backend.js"
        let components = entryPath.split(separator: "/", omittingEmptySubsequences: false)
        guard !entryPath.isEmpty, !entryPath.contains("\0"),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw AgentPluginWire.invalid }
        guard !record.directory.path.contains("\0"),
              let resolved = realpath(record.directory.path, nil) else { throw AgentPluginWire.invalid }
        defer { free(resolved) }
        let rootPath = String(cString: resolved)
        guard let parent = realpath(record.directory.deletingLastPathComponent().path, nil) else { throw AgentPluginWire.invalid }
        defer { free(parent) }
        guard rootPath == String(cString: parent) + "/" + record.manifest.id else { throw AgentPluginWire.invalid }
        let root = open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw AgentPluginWire.invalid }
        defer { close(root) }
        var before = stat()
        guard fstat(root, &before) == 0 else { throw AgentPluginWire.invalid }
        var hash = SHA256()
        var entries = 0
        var bytes = 0
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        hash.update(data: Data("JSHostContent-v1\0".utf8))
        hash.update(data: try encoder.encode(record.manifest))
        hash.update(data: Data([0]))
        var source: Data?
        try walk(root, relative: "", hash: &hash, entries: &entries, bytes: &bytes, depth: 0, entryPath: entryPath, source: &source)
        var after = stat()
        guard lstat(rootPath, &after) == 0, sameFile(before, after) else { throw AgentPluginWire.invalid }
        let entrySource: String?
        if let source {
            guard let text = String(data: source, encoding: .utf8) else { throw AgentPluginWire.invalid }
            entrySource = text
        } else { entrySource = nil }
        return Captured(digest: hash.finalize().map { String(format: "%02x", $0) }.joined(), entrySource: entrySource)
    }

    private static func walk(_ fd: Int32, relative: String, hash: inout SHA256,
                             entries: inout Int, bytes: inout Int, depth: Int,
                             entryPath: String, source: inout Data?) throws {
        guard depth <= 16 else { throw AgentPluginWire.invalid }
        let duplicate = dup(fd)
        guard duplicate >= 0 else { throw AgentPluginWire.invalid }
        guard let directory = fdopendir(duplicate) else {
            close(duplicate)
            throw AgentPluginWire.invalid
        }
        defer { closedir(directory) }
        var names: [String] = []
        errno = 0
        while let item = readdir(directory) {
            var nameStorage = item.pointee.d_name
            let capacity = MemoryLayout.size(ofValue: nameStorage)
            let name = withUnsafePointer(to: &nameStorage) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
                    String(validatingUTF8: $0)
                }
            }
            guard let name else { throw AgentPluginWire.invalid }
            if name == "." || name == ".." { continue }
            if relative.isEmpty && [".storage.json", ".plugin.log"].contains(name) { continue }
            entries += 1
            guard entries <= maximumEntries else { throw AgentPluginWire.invalid }
            names.append(name)
            errno = 0
        }
        guard errno == 0 else { throw AgentPluginWire.invalid }
        for name in names.sorted() {
            var before = stat()
            guard fstatat(fd, name, &before, AT_SYMLINK_NOFOLLOW) == 0 else { throw AgentPluginWire.invalid }
            let kind = before.st_mode & S_IFMT
            let path = relative.isEmpty ? name : relative + "/" + name
            hash.update(data: Data("\0\(kind):\(path)\0".utf8))
            if kind == S_IFDIR {
                let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw AgentPluginWire.invalid }
                defer { close(child) }
                var opened = stat()
                guard fstat(child, &opened) == 0, opened.st_dev == before.st_dev,
                      opened.st_ino == before.st_ino else { throw AgentPluginWire.invalid }
                try walk(child, relative: path, hash: &hash, entries: &entries, bytes: &bytes, depth: depth + 1,
                         entryPath: entryPath, source: &source)
                var after = stat()
                guard fstat(child, &after) == 0, sameFile(opened, after) else { throw AgentPluginWire.invalid }
            } else if kind == S_IFREG {
                guard before.st_size >= 0, before.st_size <= Int64(maximumBytes - bytes) else { throw AgentPluginWire.invalid }
                let child = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw AgentPluginWire.invalid }
                defer { close(child) }
                var opened = stat()
                guard fstat(child, &opened) == 0, sameFile(before, opened) else { throw AgentPluginWire.invalid }
                hash.update(data: Data("\(opened.st_size)\0".utf8))
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                var count: Int64 = 0
                var entryBytes: Data? = path == entryPath ? Data() : nil
                while true {
                    let readCount = buffer.withUnsafeMutableBytes { read(child, $0.baseAddress, $0.count) }
                    if readCount < 0, errno == EINTR { continue }
                    guard readCount >= 0, readCount <= maximumBytes - bytes else { throw AgentPluginWire.invalid }
                    if readCount == 0 { break }
                    bytes += readCount
                    count += Int64(readCount)
                    let chunk = Data(buffer.prefix(readCount))
                    hash.update(data: chunk)
                    entryBytes?.append(chunk)
                }
                var after = stat()
                guard count == opened.st_size, fstat(child, &after) == 0,
                      sameFile(opened, after) else { throw AgentPluginWire.invalid }
                if let entryBytes { source = entryBytes }
            } else {
                throw AgentPluginWire.invalid
            }
        }
    }

    private static func sameFile(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_mode == rhs.st_mode &&
            lhs.st_size == rhs.st_size && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec &&
            lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec &&
            lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }
}

final class PluginAgentHostCallToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func check() throws {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { throw CancellationError() }
    }
}

/// 本次宿主生命周期内的单次调用账本；取消可先于派发到达，预算耗尽不清空历史放行。
final class PluginAgentHostCallLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: Set<UUID> = []
    private var active: [UUID: PluginAgentHostCallToken] = [:]

    func begin(_ id: UUID) throws -> PluginAgentHostCallToken {
        lock.lock()
        defer { lock.unlock() }
        guard seen.count < 4096, active.count < 16, seen.insert(id).inserted else { throw AgentPluginWire.invalid }
        let token = PluginAgentHostCallToken()
        active[id] = token
        return token
    }

    func finish(_ id: UUID) {
        lock.lock()
        active.removeValue(forKey: id)
        lock.unlock()
    }

    func cancel(_ id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        if let token = active[id] { token.cancel(); return }
        guard seen.contains(id) || seen.count < 4096 else { throw AgentPluginWire.invalid }
        seen.insert(id)
    }
}

/// 新 Agent RPC 双向核对内核 PID 代次、完整凭据、可信可执行文件及子角色。
/// 不替代 daemon 的认证器，也不把同 UID、同文件名或 JS 自述当主应用。
enum PluginAgentHostPeer {
    static func application(on fd: Int32) -> AppProcessKernelSnapshot? {
        authenticatedPeer(on: fd, localRole: .pluginHost, remoteRole: .application)
    }

    static func host(on fd: Int32) -> AppProcessKernelSnapshot? {
        authenticatedPeer(on: fd, localRole: .application, remoteRole: .pluginHost)
    }

    private static func authenticatedPeer(on fd: Int32, localRole: AppProcessRole,
                                          remoteRole: AppProcessRole) -> AppProcessKernelSnapshot? {
        guard let own = AppProcessKernelSnapshot.read(pid: getpid()), own.identity.role == localRole,
              own.isMobile, own.hasTrustedExecutable,
              let peer = AppProcessKernelSnapshot.peer(on: fd), peer.identity.role == remoteRole,
              peer.identity.pid != own.identity.pid, peer.isMobile,
              peer.isTrustedApplicationExecutable(own.executable), peer.stillOwnsPeer(on: fd) else { return nil }
        return peer
    }
}

enum PluginAgentHostAdapter {
    /// 不启动引擎、不读取旧授权；只有独立宿主中当前已启用的上下文可供 Agent 发布。
    static func catalog(engine: PluginRuntimeEngine) throws -> [PluginAgentHostCatalogEntry] {
        guard engine.isStandaloneHost else { return [] }
        var result: [PluginAgentHostCatalogEntry] = []
        for context in engine.agentHostContexts() {
            guard let (_, binding) = context.agentHostIdentity.snapshot() else { continue }
            do {
                try validate(context, binding: binding, engine: engine)
                let entry = try context.agentHostCatalog(binding: binding)
                try validate(context, binding: binding, engine: engine)
                result.append(entry)
            } catch {
                // 一个变化或加载失败的插件不带走其他有效实例，也不会给它另发新票据。
                continue
            }
        }
        guard result.count <= 128, try JSONCoding.encode(result).count <= 256 * 1024 else { throw AgentPluginWire.invalid }
        return result
    }

    static func dispatch(_ request: PluginAgentHostDispatchRequest, engine: PluginRuntimeEngine) async throws -> PluginAgentHostDispatchResponse {
        try Task.checkCancellation()
        try request.validate(now: ProcessInfo.processInfo.systemUptime)
        guard engine.isStandaloneHost,
              let context = engine.agentHostContexts().first(where: { $0.pluginID == request.binding.pluginID }) else { throw AgentPluginWire.invalid }
        let token = try engine.agentHostCallLedger.begin(request.invocationID)
        defer { engine.agentHostCallLedger.finish(request.invocationID) }
        let check: @Sendable () throws -> Void = {
            try token.check()
            guard ProcessInfo.processInfo.systemUptime < request.expiresUptime else { throw AgentPluginWire.invalid }
            try validate(context, binding: request.binding, engine: engine)
        }
        return try await withTaskCancellationHandler {
            try check()
            let response = try await context.dispatchAgentHost(request, validate: check)
            try Task.checkCancellation()
            try check()
            try response.validate(for: request, now: ProcessInfo.processInfo.systemUptime)
            return response
        } onCancel: {
            token.cancel()
        }
    }

    private static func validate(_ context: PluginJSContext, binding: PluginAgentHostBinding, engine: PluginRuntimeEngine) throws {
        try binding.validate()
        guard engine.agentHostContexts().contains(where: { $0 === context }),
              let (captured, current) = context.agentHostIdentity.snapshot(), current == binding,
              let record = engine.store.pluginRecord(id: binding.pluginID), record.enabled,
              record.manifest == captured.manifest, record.config == captured.config,
              try PluginAgentHostContent.digest(record) == binding.contentDigest,
              context.agentHostIdentity.matches(binding) else { throw AgentPluginWire.invalid }
    }
}
