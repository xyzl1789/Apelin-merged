import ApelinCore
import ApelinDebArchive
import ApelinProtocol
import ApelinToolchain
import Darwin
import Foundation

/// 管理 Android SDK、JDK、Gradle、NDK 和签名密钥；所有组件都保存在 Android 数据目录内。
public final class AndroidEnvironmentService: @unchecked Sendable {
    public let layout: EnvironmentLayout
    private let lock = PthreadLock()
    private var registryUnreadable = false
    private let signingSecrets: any AndroidSigningSecretStore
    private struct RegistryDocument: Codable {
        var components: PreservedList<AndroidInstalledComponent>
        var keystores: PreservedList<AndroidKeystoreSummary>
        var mirrorBaseURL: String?
        var defaultVersions: [String: String]?
        var buildPerformanceProfile: AndroidBuildPerformanceProfile?

        init(
            components: PreservedList<AndroidInstalledComponent> = PreservedList(),
            keystores: PreservedList<AndroidKeystoreSummary> = PreservedList(),
            mirrorBaseURL: String? = nil,
            defaultVersions: [String: String]? = nil,
            buildPerformanceProfile: AndroidBuildPerformanceProfile? = nil
        ) {
            self.components = components
            self.keystores = keystores
            self.mirrorBaseURL = mirrorBaseURL
            self.defaultVersions = defaultVersions
            self.buildPerformanceProfile = buildPerformanceProfile
        }
    }

    public init(layout: EnvironmentLayout, signingSecrets: any AndroidSigningSecretStore = KeychainAndroidSigningSecretStore()) {
        self.layout = layout
        self.signingSecrets = signingSecrets
    }

    public func catalog() -> AndroidCatalogResponse {
        AndroidCatalogResponse(items: AndroidCatalog.releases.compactMap { release in
            guard let kind = AndroidComponentKind(rawValue: release.kind) else { return nil }
            return AndroidCatalogItem(
                id: release.id, kind: kind, displayName: release.displayName,
                version: release.version, requiredForBase: release.requiredForBase,
                downloadBytes: release.downloadBytes, notes: release.notes
            )
        })
    }

    public func status() -> AndroidStatusResponse {
        let registry = loadRegistry()
        let present = installedComponents(registry)
        let kinds = Set(present.map(\.kind))
        let baseReady = Set([AndroidComponentKind.jdk, .platform, .buildTools, .platformTools, .gradle]).isSubset(of: kinds)
        let ndkReady = kinds.contains(.cmake) && kinds.contains(.ndk)
        return AndroidStatusResponse(
            baseReady: baseReady,
            ndkReady: ndkReady,
            components: present,
            mirrorBaseURL: registry.mirrorBaseURL,
            defaultVersions: resolvedDefaultVersions(present: present, saved: registry.defaultVersions),
            buildPerformanceProfile: registry.buildPerformanceProfile ?? .balanced,
            localRuntimeReady: localRuntimeIsReady()
        )
    }

    public func setDefaults(_ request: AndroidSetDefaultsRequest) throws -> AndroidStatusResponse {
        var registry = loadRegistry()
        let present = installedComponents(registry)
        var defaults = registry.defaultVersions ?? [:]
        for (rawKind, rawVersion) in request.defaultVersions {
            guard let kind = AndroidComponentKind(rawValue: rawKind) else {
                throw ApelinError(.badRequest, "未知的 Android 组件类型：\(rawKind)")
            }
            let version = rawVersion.trimmingCharacters(in: .whitespacesAndNewlines)
            if version.isEmpty { defaults.removeValue(forKey: rawKind); continue }
            guard present.contains(where: { $0.kind == kind && $0.version == version }) else {
                throw ApelinError(.notFound, "未安装 \(rawKind) 版本 \(version)")
            }
            defaults[rawKind] = version
        }
        registry.defaultVersions = defaults.isEmpty ? nil : defaults
        if let profile = request.buildPerformanceProfile { registry.buildPerformanceProfile = profile }
        try saveRegistry(registry)
        return status()
    }

    public func install(
        _ request: AndroidInstallRequest,
        staging: URL,
        reporter: TaskReporter
    ) async throws -> AndroidStatusResponse {
        let releases = AndroidCatalog.expand(componentIDs: request.componentIDs)
        guard !releases.isEmpty else { throw ApelinError(.badRequest, "没有匹配的 Android 组件") }
        try layout.make(layout.data.android)
        for directory in [layout.data.androidJDK, layout.data.androidSDK, layout.data.androidGradle,
                          layout.data.androidGradleHome, layout.data.androidKeystores] { try layout.make(directory) }

        var registry = loadRegistry()
        try ensureRegistryWritable()
        let mirror = request.mirrorBaseURL ?? registry.mirrorBaseURL
        if let explicit = request.mirrorBaseURL { registry.mirrorBaseURL = explicit.isEmpty ? nil : explicit }
        for (index, release) in releases.enumerated() {
            try reporter.checkCancelled()
            reporter.stage("install:\(release.id)")
            reporter.progress("install", completed: Int64(index), total: Int64(releases.count), detail: release.displayName)
            let work = staging.appendingPathComponent(release.id, isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let destination = layout.data.android.appendingPathComponent(release.relativeDestination, isDirectory: true)
            var retargetedInStaging = false
            switch release.archiveKind {
            case .debPair:
                let debRoot = work.appendingPathComponent("tree", isDirectory: true)
                try FileManager.default.createDirectory(at: debRoot, withIntermediateDirectories: true)
                let urls = release.resolvedURLs(mirrorBaseURL: mirror)
                guard urls.count == 2 else { throw ApelinError(.badRequest, "JDK 组件的归档地址无效") }
                for (index, url) in urls.enumerated() {
                    let archive = work.appendingPathComponent("\(release.id)-\(index).deb")
                    try await download(url, to: archive, reporter: reporter)
                    try extractDeb(archive, into: debRoot)
                }
                if release.needsMachORetarget { _ = try AndroidMachORetargeter.retargetTree(under: debRoot); retargetedInStaging = true }
                try layout.make(destination.deletingLastPathComponent())
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: debRoot, to: destination)
            case .zip, .tarArchive:
                guard let url = installURL(for: release, request: request, mirror: mirror) else {
                    throw ApelinError(.badRequest, "组件 \(release.id) 没有可用下载地址，请使用导入操作")
                }
                let archive = work.appendingPathComponent(url.lastPathComponent.isEmpty ? "download" : url.lastPathComponent)
                try await download(url, to: archive, reporter: reporter)
                try extractArchive(archive, to: destination, guestRootfs: release.id == "android-vm-kernarium-lineage24")
            case .selectiveNDKZip:
                guard let url = installURL(for: release, request: request, mirror: mirror) else {
                    throw ApelinError(.badRequest, "NDK 组件没有可用下载地址")
                }
                let tree = work.appendingPathComponent("tree", isDirectory: true)
                try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
                try await installSelectiveNDK(from: url, into: tree, reporter: reporter)
                if release.needsMachORetarget {
                    _ = try AndroidMachORetargeter.retargetTree(under: tree)
                    retargetedInStaging = true
                }
                try layout.make(destination.deletingLastPathComponent())
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: tree, to: destination)
            }
            if release.kind == "gradle" {
                try AndroidCatalog.patchGradleScriptRootfsPrefix(at: destination.appendingPathComponent("gradle-\(release.version)/bin/gradle"))
                try AndroidCatalog.patchGradleScriptRootfsPrefix(at: destination.appendingPathComponent("bin/gradle"))
            }
            if release.needsMachORetarget && !retargetedInStaging {
                _ = try AndroidMachORetargeter.retargetTree(under: destination)
            }
            try AndroidCatalog.writeStandardLicenses(in: layout.data.androidSDK)
            guard let kind = AndroidComponentKind(rawValue: release.kind) else { continue }
            let record = AndroidInstalledComponent(
                id: release.id, kind: kind, version: release.version,
                relativePath: release.relativeDestination, digest: "verified:\(release.version)",
                installedAt: Date(), selfTestPassed: runComponentSelfTest(release: release, destination: destination)
            )
            registry.components.items.removeAll { $0.id == release.id }
            registry.components.items.append(record)
            try saveRegistry(registry)
        }
        reporter.progress("install", completed: Int64(releases.count), total: Int64(releases.count), detail: "完成")
        return status()
    }

    public func remove(_ request: AndroidRemoveRequest, reporter: TaskReporter) throws -> AndroidStatusResponse {
        var registry = loadRegistry()
        let requested = Set(request.componentIDs)
        let ids = Set(AndroidCatalog.expand(componentIDs: request.componentIDs).map(\.id))
        let targets = registry.components.items.filter { item in
            requested.contains("all") || ids.contains(item.id)
                || (requested.contains("base") && [.jdk, .platform, .buildTools, .platformTools, .gradle].contains(item.kind))
                || (requested.contains("ndk") && [.cmake, .ndk].contains(item.kind))
        }
        guard !targets.isEmpty else { throw ApelinError(.badRequest, "没有匹配的已安装组件") }
        for (index, item) in targets.enumerated() {
            try reporter.checkCancelled()
            reporter.stage("remove:\(item.id)")
            reporter.progress("remove", completed: Int64(index), total: Int64(targets.count), detail: item.id)
            let url = layout.data.android.appendingPathComponent(item.relativePath)
            guard CanonicalPath.isCanonical(url.path, inside: layout.data.android.path) else { continue }
            try? FileManager.default.removeItem(at: url)
        }
        let removed = Set(targets.map(\.id))
        registry.components.items.removeAll { removed.contains($0.id) }
        try saveRegistry(registry)
        return status()
    }

    public func selfTest(includeNDK: Bool, reporter: TaskReporter) throws -> AndroidStatusResponse {
        var registry = loadRegistry()
        for index in registry.components.items.indices {
            let item = registry.components.items[index]
            if !includeNDK, item.kind == .ndk || item.kind == .cmake { continue }
            guard let release = AndroidCatalog.release(id: item.id) else { continue }
            reporter.stage("selftest:\(item.id)")
            let destination = layout.data.android.appendingPathComponent(item.relativePath)
            registry.components.items[index].selfTestPassed = runComponentSelfTest(release: release, destination: destination)
        }
        try saveRegistry(registry)
        return status()
    }

    public func listKeystores() -> AndroidKeystoreListResponse {
        let registry = loadRegistry()
        let values = registry.keystores.items.filter {
            safeRegisteredPath($0.relativePath) != nil
        }
        return AndroidKeystoreListResponse(keystores: values)
    }

    public func createKeystore(_ request: AndroidKeystoreCreateRequest) throws -> AndroidKeystoreSummary {
        let id = request.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = AndroidSigningSecret(alias: request.alias, storePassword: request.storePassword, keyPassword: request.keyPassword)
        guard AndroidSigningSecret.isValidID(id), secret.isValid else {
            throw ApelinError(.badRequest, "密钥库 ID、别名或密码无效；密码至少为 6 个字符。")
        }
        var registry = loadRegistry()
        try ensureRegistryWritable()
        try layout.make(layout.data.androidKeystores)
        let relativePath = "keystores/\(id).jks"
        let destination = layout.data.android.appendingPathComponent(relativePath)
        guard !FileManager.default.fileExists(atPath: destination.path), try signingSecrets.load(id: id) == nil else {
            throw ApelinError(.conflict, "密钥库 \(id) 已存在，或其钥匙串记录需要先恢复。")
        }
        guard let keytool = resolveJDKBinary(named: "keytool") else {
            throw ApelinError(.unavailable, "尚未安装 OpenJDK 17")
        }
        var environment = try runtimeEnv()
        environment["APELIN_ANDROID_STORE_PASS"] = request.storePassword
        environment["APELIN_ANDROID_KEY_PASS"] = request.keyPassword
        let result = try runSimpleCommand(
            executable: keytool.path,
            arguments: ["-J-Xmx256m", "-J-XX:ReservedCodeCacheSize=32m",
                        "-J-XX:-UseCompressedClassPointers", "-J-XX:-UseCompressedOops",
                        "-genkeypair", "-storetype", "JKS", "-keystore", destination.path,
                        "-storepass:env", "APELIN_ANDROID_STORE_PASS", "-keypass:env", "APELIN_ANDROID_KEY_PASS",
                        "-alias", request.alias, "-keyalg", "RSA", "-keysize", "2048",
                        "-validity", "10000", "-dname", request.distinguishedName],
            environment: environment
        )
        guard result.status == 0 else {
            try? FileManager.default.removeItem(at: destination)
            throw ApelinError(.internal, "keytool 执行失败（状态码 \(result.status)）。")
        }
        guard chmod(destination.path, 0o600) == 0 else {
            try? FileManager.default.removeItem(at: destination)
            throw ApelinError(.unavailable, "无法安全设置密钥库文件权限")
        }
        let summary = AndroidKeystoreSummary(id: id, alias: request.alias, relativePath: relativePath, managed: true, createdAt: Date())
        do {
            try signingSecrets.save(secret, id: id)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        registry.keystores.items.removeAll { $0.id == id }
        registry.keystores.items.append(summary)
        // 若登记失败，保留已生成的密钥和钥匙串材料，避免丢失不可重建的签名身份。
        try saveRegistry(registry)
        return summary
    }

    public func importLocalRuntime(
        _ request: AndroidLocalRuntimeImportRequest,
        staging: URL,
        reporter: TaskReporter
    ) throws -> AndroidStatusResponse {
        guard !CanonicalPath.containsNUL(request.archivePath), let path = CanonicalPath.resolve(request.archivePath),
              FileManager.default.fileExists(atPath: path) else {
            throw ApelinError(.notFound, "运行时归档不存在")
        }
        guard let release = AndroidCatalog.release(id: request.componentID), release.kind == "localRuntime" else {
            throw ApelinError(.badRequest, "未知的本地运行时组件")
        }
        var registry = loadRegistry()
        try ensureRegistryWritable()
        try layout.make(layout.data.androidRuntime)
        let destination = layout.data.android.appendingPathComponent(release.relativeDestination, isDirectory: true)
        reporter.stage("extracting")
        try extractArchive(URL(fileURLWithPath: path), to: destination, guestRootfs: release.id == "android-vm-kernarium-lineage24")
        if release.needsMachORetarget { _ = try AndroidMachORetargeter.retargetTree(under: destination) }
        guard runtimeComponentIsReady(release, at: destination) else {
            throw ApelinError(.badRequest, "本地运行时归档不完整：缺少当前组件的引擎、固件或 Android 系统镜像")
        }
        registry.components.items.removeAll { $0.id == release.id }
        registry.components.items.append(AndroidInstalledComponent(
            id: release.id, kind: .localRuntime, version: release.version,
            relativePath: release.relativeDestination, digest: "imported:\(URL(fileURLWithPath: path).lastPathComponent)",
            installedAt: Date(), selfTestPassed: true
        ))
        try saveRegistry(registry)
        reporter.progress("validating", completed: 1, total: 1, detail: release.displayName)
        _ = staging
        return status()
    }

    // MARK: Helpers

    private func installedComponents(_ registry: RegistryDocument) -> [AndroidInstalledComponent] {
        registry.components.items.filter { safeRegisteredPath($0.relativePath) != nil }
    }

    private func safeRegisteredPath(_ relativePath: String) -> URL? {
        guard CanonicalPath.isPlainRelative(relativePath),
              let root = CanonicalPath.resolve(layout.data.android.path),
              let resolved = CanonicalPath.resolve(layout.data.android.appendingPathComponent(relativePath).path),
              resolved != root, CanonicalPath.isCanonical(resolved, inside: root),
              FileManager.default.fileExists(atPath: resolved) else { return nil }
        return URL(fileURLWithPath: resolved)
    }

    private func resolvedDefaultVersions(present: [AndroidInstalledComponent], saved: [String: String]?) -> [String: String] {
        var result: [String: String] = [:]
        for kind in [AndroidComponentKind.platform, .buildTools, .gradle, .cmake, .ndk] {
            let values = present.filter { $0.kind == kind }
            guard !values.isEmpty else { continue }
            if let saved = saved?[kind.rawValue], values.contains(where: { $0.version == saved }) {
                result[kind.rawValue] = saved
            } else if let recommended = AndroidCatalog.recommendedDefaults[kind.rawValue], values.contains(where: { $0.version == recommended }) {
                result[kind.rawValue] = recommended
            } else {
                result[kind.rawValue] = values.max { AndroidCatalog.compareVersions($0.version, $1.version) == .orderedAscending }?.version
            }
        }
        return result
    }

    private func runtimeComponentIsReady(_ release: AndroidCatalog.Release, at destination: URL) -> Bool {
        switch release.id {
        case "android-vm-qemu-ios":
            return FileManager.default.isExecutableFile(atPath: destination.appendingPathComponent("bin/qemu-system-aarch64").path)
                && FileManager.default.isReadableFile(atPath: destination.appendingPathComponent("share/qemu/edk2-aarch64-code.fd").path)
        case "android-vm-lineage-arm64":
            return ["vda.qcow2", "vdb.qcow2"].allSatisfy { runtimeFile(named: $0, under: destination) != nil }
                && runtimeFile(named: "efi_vars.fd", under: destination).map(AndroidLocalRuntimeService.isUsableEFIVars(at:)) == true
        case "android-vm-kernarium-ios17":
            return FileManager.default.isExecutableFile(atPath: destination.appendingPathComponent("bin/kernarium-android").path)
        case "android-vm-kernarium-lineage24":
            return ((try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? []).contains { !$0.hasPrefix(".") }
        default:
            return false
        }
    }

    private func localRuntimeIsReady() -> Bool {
        let root = layout.data.androidRuntime
        let qemu = root.appendingPathComponent("qemu", isDirectory: true)
        let vm = root.appendingPathComponent("vm-image", isDirectory: true)
        let qemuReady = FileManager.default.isExecutableFile(atPath: qemu.appendingPathComponent("bin/qemu-system-aarch64").path)
            && FileManager.default.fileExists(atPath: qemu.appendingPathComponent("share/qemu/edk2-aarch64-code.fd").path)
            && runtimeFile(named: "vda.qcow2", under: vm) != nil
            && runtimeFile(named: "vdb.qcow2", under: vm) != nil
            && runtimeFile(named: "efi_vars.fd", under: vm).map(AndroidLocalRuntimeService.isUsableEFIVars(at:)) == true
        let kernarium = root.appendingPathComponent("kernarium", isDirectory: true)
        let rootfs = root.appendingPathComponent("kernarium-rootfs", isDirectory: true)
        let kernariumReady = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 17
            && FileManager.default.isExecutableFile(atPath: kernarium.appendingPathComponent("bin/kernarium-android").path)
            && (((try? FileManager.default.contentsOfDirectory(atPath: rootfs.path)) ?? []).contains(where: { !$0.hasPrefix(".") }))
        return qemuReady || kernariumReady
    }

    private func runtimeFile(named name: String, under directory: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return nil }
        for case let url as URL in enumerator where url.lastPathComponent == name {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { return url }
        }
        return nil
    }

    private func installURL(for release: AndroidCatalog.Release, request: AndroidInstallRequest, mirror: String?) -> URL? {
        if let custom = request.customURL?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            guard let url = URL(string: custom), url.scheme?.lowercased() == "https", url.host != nil,
                  url.user == nil, url.password == nil else { return nil }
            return url
        }
        guard let url = release.resolvedURLs(mirrorBaseURL: mirror).first,
              url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    private func installSelectiveNDK(from url: URL, into destination: URL, reporter: TaskReporter) async throws {
        let total = try await probeRemoteArchiveSize(url: url)
        let tailSize: UInt64 = min(total, 65_557)
        let tail = try await fetchRange(from: url, start: total - tailSize, end: total - 1, total: total)
        let directory = try AndroidRemoteZip.parseEOCD(tail: tail)
        guard directory.cdSize <= 64 * 1024 * 1024,
              directory.cdOffset <= total,
              directory.cdSize <= total - directory.cdOffset else {
            throw ApelinError(.badRequest, "NDK ZIP 中央目录尺寸无效")
        }
        let central = try await fetchRange(from: url, start: directory.cdOffset, end: directory.cdOffset + directory.cdSize - 1, total: total)
        let entries = try AndroidRemoteZip.parseCentralDirectory(
            central, expectedEntryCount: directory.entryCount, filter: AndroidCatalog.shouldIncludeNDKEntry
        )
        guard !entries.isEmpty else { throw ApelinError(.badRequest, "NDK ZIP 中没有找到 arm64-v8a 工具链文件") }
        let batches = AndroidRemoteZip.coalesceBatches(entries: entries, archiveTotalSize: total)
        guard !batches.isEmpty else { throw ApelinError(.badRequest, "NDK ZIP 没有可下载的数据段") }
        let byteTotal = batches.reduce(Int64(0)) { $0 + Int64($1.end - $1.start + 1) }
        var fetched: Int64 = 0
        reporter.progress("ndk", completed: 0, total: byteTotal, detail: "NDK（选择性 arm64-v8a）")
        for (index, batch) in batches.enumerated() {
            try reporter.checkCancelled()
            let bytes = try await fetchRange(from: url, start: batch.start, end: batch.end, total: total)
            try AndroidRemoteZip.extractBatch(batch, data: bytes, into: destination)
            fetched += Int64(bytes.count)
            reporter.progress("ndk", completed: fetched, total: byteTotal, detail: "NDK（选择性 arm64-v8a，\(index + 1)/\(batches.count)）")
        }
    }

    /// iOS 的 URLSession 对部分 HEAD 响应会把 expectedContentLength 报为 -1，
    /// 即使服务器实际返回了 Content-Length。先读取原始响应头，失败后用
    /// 一个字节的 Range GET 从 Content-Range 取得 ZIP 总大小。
    private func probeRemoteArchiveSize(url: URL) async throws -> UInt64 {
        var head = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 60
        )
        head.httpMethod = "HEAD"
        head.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let (_, response) = try? await URLSession.shared.data(for: head),
           let http = response as? HTTPURLResponse,
           (200 ... 299).contains(http.statusCode)
        {
            if let raw = http.value(forHTTPHeaderField: "Content-Length"),
               let length = UInt64(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
               length > 65_536
            {
                return length
            }
            if http.expectedContentLength > 65_536 {
                return UInt64(http.expectedContentLength)
            }
        }

        var range = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 60
        )
        range.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        range.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (_, response) = try await URLSession.shared.data(for: range)
        if let http = response as? HTTPURLResponse,
           http.statusCode == 206,
           let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
           let slash = contentRange.lastIndex(of: "/"),
           let total = UInt64(contentRange[contentRange.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)),
           total > 65_536
        {
            return total
        }

        throw ApelinError(.unavailable, "NDK 服务器未提供可用于 Range 下载的归档大小：\(url.host ?? "")")
    }

    private func fetchRange(from url: URL, start: UInt64, end: UInt64, total: UInt64) async throws -> Data {
        guard start <= end, end < total else { throw ApelinError(.badRequest, "NDK ZIP Range 越界") }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 180
        )
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        let (data, response) = try await URLSession.shared.data(for: request)
        let expected = end - start + 1
        guard let http = response as? HTTPURLResponse,
              (http.statusCode == 206 || http.statusCode == 200),
              UInt64(data.count) == expected,
              http.statusCode != 206 || http.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(start)-\(end)/") == true else {
            throw ApelinError(.unavailable, "NDK 服务器未返回完整的指定 Range：\(start)-\(end)")
        }
        return data
    }

    static func validateDownloadedResponse(
        _ response: URLResponse,
        downloadedURL: URL,
        sourceURL: URL
    ) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: downloadedURL)
            throw ApelinError(.unavailable, "下载失败：\(sourceURL.lastPathComponent)")
        }
        return http
    }

    private func download(_ url: URL, to destination: URL, reporter: TaskReporter) async throws {
        var request = URLRequest(url: url)
        request.timeoutInterval = 600
        try reporter.checkCancelled()
        reporter.stage("downloading")
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".download-\(UUID().uuidString)")
        let (downloadedURL, response) = try await AndroidDownloadProgress.download(
            request,
            to: temporary,
            reporter: reporter
        )
        try reporter.checkCancelled()
        let http = try Self.validateDownloadedResponse(
            response,
            downloadedURL: downloadedURL,
            sourceURL: url
        )
        let downloaded = (try? FileManager.default.attributesOfItem(atPath: downloadedURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        reporter.progress(
            "downloading", completed: downloaded,
            total: http.expectedContentLength > 0 ? http.expectedContentLength : nil,
            detail: url.lastPathComponent
        )
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: downloadedURL, to: destination)
        reporter.stage("extracting")
    }

    private func extractDeb(_ archive: URL, into destination: URL) throws {
        try layout.make(destination)
        let contents = try DebArchiveReader.contents(of: .path(archive.path), contentsLimit: 512 << 20)
        let root = destination.standardizedFileURL.path
        var links: [(String, String)] = []
        var hardLinks: [(String, String)] = []

        func safeRelative(_ raw: String) throws -> String {
            guard !CanonicalPath.containsNUL(raw) else { throw ApelinError(.badRequest, "Debian 归档包含 NUL 路径") }
            let value = raw.hasPrefix("/") ? String(raw.dropFirst()) : raw
            let parts = value.split(separator: "/", omittingEmptySubsequences: false)
            guard !value.isEmpty,
                  parts.allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." }) else {
                throw ApelinError(.badRequest, "Debian 归档路径越界：\(raw)")
            }
            return value
        }

        func safeParents(of target: URL) throws {
            let relative = String(target.standardizedFileURL.path.dropFirst(root.count + 1))
            var current = destination
            let parents = relative.split(separator: "/").dropLast()
            for component in parents {
                current.appendPathComponent(String(component), isDirectory: true)
                var metadata = stat()
                if lstat(current.path, &metadata) == 0 {
                    guard metadata.st_mode & S_IFMT == S_IFDIR else {
                        throw ApelinError(.denied, "拒绝穿过非目录的 Debian 路径：\(current.lastPathComponent)")
                    }
                } else if errno == ENOENT {
                    try FileManager.default.createDirectory(at: current, withIntermediateDirectories: false)
                } else {
                    throw ApelinError(.unavailable, "无法检查 Debian 归档目录：\(current.lastPathComponent)")
                }
            }
        }

        for entry in contents.entries {
            let relative = try safeRelative(entry.path)
            let relativeParts = relative.split(separator: "/", omittingEmptySubsequences: false)
            let targetPath = relativeParts.reduce(root) { current, part in
                current + "/" + part
            }
            let target = URL(fileURLWithPath: targetPath)
            guard CanonicalPath.isCanonical(targetPath, inside: root) else {
                throw ApelinError(.denied, "Debian 归档路径不在组件目录中：\(relative)")
            }
            try safeParents(of: target)
            switch entry.kind {
            case .directory:
                if !FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                }
            case .file:
                guard let data = entry.contents else { throw ApelinError(.badRequest, "Debian 归档文件过大或未能读取：\(relative)") }
                try? FileManager.default.removeItem(at: target)
                try data.write(to: target, options: .atomic)
                chmod(target.path, mode_t(entry.mode & 0o777))
            case let .symbolicLink(targetPath):
                guard isSafeRelativeLink(targetPath, from: relative) else {
                    throw ApelinError(.denied, "Debian 符号链接越出组件目录：\(relative)")
                }
                links.append((relative, targetPath))
            case let .hardLink(targetPath):
                hardLinks.append((relative, try safeRelative(targetPath)))
            case .other:
                throw ApelinError(.badRequest, "Debian 归档含不支持的特殊文件：\(relative)")
            }
        }

        for (relative, sourceRelative) in hardLinks {
            let source = destination.appendingPathComponent(sourceRelative)
            var metadata = stat()
            guard lstat(source.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
                throw ApelinError(.badRequest, "Debian 硬链接目标不是普通文件：\(sourceRelative)")
            }
            let target = destination.appendingPathComponent(relative)
            try safeParents(of: target)
            try? FileManager.default.removeItem(at: target)
            guard link(source.path, target.path) == 0 else { throw ApelinError(.unavailable, "无法创建 Debian 硬链接：\(relative)") }
        }
        for (relative, linkTarget) in links {
            let target = destination.appendingPathComponent(relative)
            try safeParents(of: target)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.createSymbolicLink(atPath: target.path, withDestinationPath: linkTarget)
        }
    }

    private func isSafeRelativeLink(_ target: String, from relative: String) -> Bool {
        guard !target.isEmpty, !target.hasPrefix("/"), !CanonicalPath.containsNUL(target) else { return false }
        var components = Array(relative.split(separator: "/").dropLast().map(String.init))
        for part in target.split(separator: "/", omittingEmptySubsequences: false) {
            if part.isEmpty || part == "." { continue }
            if part == ".." {
                guard !components.isEmpty else { return false }
                components.removeLast()
            } else {
                components.append(String(part))
            }
        }
        return !components.isEmpty
    }

    private func extractArchive(_ archive: URL, to destination: URL, guestRootfs: Bool = false) throws {
        let parent = destination.deletingLastPathComponent()
        try layout.make(parent)
        let temporary = parent.appendingPathComponent(".extract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try ArchiveExtractor().extract(.path(archive.path), into: temporary)
        var source = temporary
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: temporary.path))?.filter { !$0.hasPrefix(".") } ?? []
        if entries.count == 1 {
            let candidate = temporary.appendingPathComponent(entries[0])
            var metadata = stat()
            if lstat(candidate.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR { source = candidate }
        }
        var sourceMetadata = stat()
        guard lstat(source.path, &sourceMetadata) == 0, sourceMetadata.st_mode & S_IFMT == S_IFDIR,
              let root = CanonicalPath.resolve(source.path),
              let paths = FileManager.default.enumerator(at: source, includingPropertiesForKeys: [.isSymbolicLinkKey]) else {
            throw ApelinError(.unavailable, "无法检查 Android 归档目录")
        }
        for case let item as URL in paths {
            let values = try item.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values.isSymbolicLink == true, !guestRootfs {
                guard let resolved = CanonicalPath.resolve(item.path),
                      resolved != root, CanonicalPath.isCanonical(resolved, inside: root) else {
                    throw ApelinError(.denied, "Android 归档中的符号链接越出组件目录或目标不存在")
                }
            }
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: source, to: destination)
    }

    private func runComponentSelfTest(release: AndroidCatalog.Release, destination: URL) -> Bool {
        switch release.kind {
        case "jdk":
            guard let java = resolveJDKBinary(named: "java") else { return false }
            return (try? runSimpleCommand(executable: java.path, arguments: ["-version"], environment: runtimeEnv()).status) == 0
        case "buildTools":
            return (try? runSimpleCommand(executable: destination.appendingPathComponent("aapt2").path, arguments: ["version"], environment: runtimeEnv()).status) == 0
        case "platformTools":
            return (try? runSimpleCommand(executable: destination.appendingPathComponent("adb").path, arguments: ["version"], environment: runtimeEnv()).status) == 0
        case "cmake":
            return FileManager.default.isExecutableFile(atPath: destination.appendingPathComponent("bin/cmake").path)
        case "ndk":
            return FileManager.default.fileExists(atPath: destination.appendingPathComponent("toolchains/llvm/prebuilt/darwin-x86_64/bin/clang").path)
                || FileManager.default.fileExists(atPath: destination.appendingPathComponent("toolchains/llvm/prebuilt/darwin-arm64/bin/clang").path)
        case "platform":
            return FileManager.default.fileExists(atPath: destination.appendingPathComponent("android.jar").path)
        case "gradle":
            return FileManager.default.fileExists(atPath: destination.appendingPathComponent("gradle-\(release.version)/bin/gradle").path)
                || FileManager.default.fileExists(atPath: destination.appendingPathComponent("bin/gradle").path)
        case "localRuntime":
            return runtimeComponentIsReady(release, at: destination)
        default:
            return FileManager.default.fileExists(atPath: destination.path)
        }
    }

    private func resolveJDKBinary(named name: String) -> URL? {
        let candidates = [
            layout.data.androidJDK.appendingPathComponent("17/bin/\(name)"),
            layout.data.androidJDK.appendingPathComponent("17/usr/lib/jvm/java-17-openjdk/bin/\(name)")
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func runtimeEnv() throws -> [String: String] {
        do {
            return try AndroidToolEnvironment.make(dataFolder: layout.data, installRoot: layout.installRoot, home: layout.home)
        } catch let error as AndroidToolEnvironmentFailure {
            throw ApelinError(.unavailable, error.message)
        }
    }

    private func loadRegistry() -> RegistryDocument {
        lock.withLock {
            let url = layout.data.androidRegistry
            guard FileManager.default.fileExists(atPath: url.path) else { return RegistryDocument() }
            do {
                let data = try Data(contentsOf: url)
                return try JSONCoding.decode(RegistryDocument.self, from: data)
            } catch {
                if UnreadableFile.setAside(url) == nil { registryUnreadable = true }
                return RegistryDocument()
            }
        }
    }

    private func ensureRegistryWritable() throws {
        try lock.withLock {
            guard !registryUnreadable else {
                throw ApelinError(.unavailable, "Android 注册表无法读取且未能安全隔离；为保护原文件，本次更改未保存")
            }
        }
    }

    private func saveRegistry(_ registry: RegistryDocument) throws {
        try lock.withLock {
            guard !registryUnreadable else {
                throw ApelinError(.unavailable, "Android 注册表无法读取且未能安全隔离；为保护原文件，本次更改未保存")
            }
            try layout.make(layout.data.android)
            try JSONCoding.encoder(pretty: true).encode(registry).write(to: layout.data.androidRegistry, options: .atomic)
        }
    }

    private func runSimpleCommand(executable: String, arguments: [String], environment: [String: String]) throws -> (status: Int32, output: String) {
        var fds: [Int32] = [0, 0]
        guard Darwin.pipe(&fds) == 0 else { throw POSIXError(.EMFILE) }
        let (readEnd, writeEnd) = (fds[0], fds[1])
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 2)
        let args = [executable] + arguments
        let env = environment.map { "\($0.key)=\($0.value)" }
        let cArgs = args.map { strdup($0) } + [nil]
        let cEnv = env.map { strdup($0) } + [nil]
        defer { cArgs.forEach { free($0) }; cEnv.forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable, &actions, nil, cArgs, cEnv)
        close(writeEnd)
        guard result == 0 else { close(readEnd); throw ApelinError(.unavailable, "无法启动 \(executable)") }
        var output = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(readEnd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            output.append(buffer, count: count)
        }
        close(readEnd)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        let code = (status & 0x7F) == 0 ? ((status >> 8) & 0xFF) : 128 + (status & 0x7F)
        return (code, String(decoding: output, as: UTF8.self))
    }
}
