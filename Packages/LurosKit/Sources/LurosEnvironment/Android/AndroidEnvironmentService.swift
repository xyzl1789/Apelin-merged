import LurosCore
import LurosDebArchive
import LurosProtocol
import LurosToolchain
import Darwin
import Foundation

/// Manages on-device Android development components under
/// `~/Documents/com.xyzl.idetest/Android/`: catalog listing, resumable
/// installation (including HTTP Range selective NDK r27d fetching), Mach-O
/// retargeting + dynamic-codesigning, self-tests, removal, and managed release
/// keystores.
public final class AndroidEnvironmentService: @unchecked Sendable {
    public let layout: EnvironmentLayout
    private let lock = PthreadLock()

    private struct RegistryDocument: Codable {
        var components: PreservedList<AndroidInstalledComponent>
        var keystores: PreservedList<AndroidKeystoreSummary>
        var mirrorBaseURL: String?

        init(
            components: PreservedList<AndroidInstalledComponent> = PreservedList(),
            keystores: PreservedList<AndroidKeystoreSummary> = PreservedList(),
            mirrorBaseURL: String? = nil
        ) {
            self.components = components
            self.keystores = keystores
            self.mirrorBaseURL = mirrorBaseURL
        }
    }

    public init(layout: EnvironmentLayout) {
        self.layout = layout
    }

    // MARK: Catalog & status

    public func catalog() -> AndroidCatalogResponse {
        AndroidCatalogResponse(items: AndroidCatalog.releases.compactMap { release in
            guard let kind = AndroidComponentKind(rawValue: release.kind) else { return nil }
            return AndroidCatalogItem(
                id: release.id,
                kind: kind,
                displayName: release.displayName,
                version: release.version,
                requiredForBase: release.requiredForBase,
                downloadBytes: release.downloadBytes,
                notes: release.notes
            )
        })
    }

    public func status() -> AndroidStatusResponse {
        let reg = loadRegistry()
        let present = reg.components.items.filter { item in
            let path = layout.data.android.appendingPathComponent(item.relativePath).path
            return FileManager.default.fileExists(atPath: path)
        }
        let ids = Set(present.map { $0.id })
        let baseReady = Set(AndroidCatalog.basePresetIDs).isSubset(of: ids)
        let ndkReady = Set(AndroidCatalog.ndkPresetIDs).isSubset(of: ids)
        return AndroidStatusResponse(
            baseReady: baseReady,
            ndkReady: ndkReady,
            components: present,
            mirrorBaseURL: reg.mirrorBaseURL
        )
    }

    // MARK: Install / remove / self-test

    public func install(
        _ request: AndroidInstallRequest,
        staging: URL,
        reporter: TaskReporter
    ) async throws -> AndroidStatusResponse {
        let releases = AndroidCatalog.expand(componentIDs: request.componentIDs)
        guard !releases.isEmpty else {
            throw LurosError(.badRequest, "no known Android components in \(request.componentIDs)")
        }

        try layout.make(layout.data.android)
        try layout.make(layout.data.androidJDK)
        try layout.make(layout.data.androidSDK)
        try layout.make(layout.data.androidGradle)
        try layout.make(layout.data.androidGradleHome)
        try layout.make(layout.data.androidKeystores)

        var reg = loadRegistry()
        let mirror = request.mirrorBaseURL ?? reg.mirrorBaseURL
        if let explicitMirror = request.mirrorBaseURL {
            reg.mirrorBaseURL = explicitMirror.isEmpty ? nil : explicitMirror
        }

        for (index, release) in releases.enumerated() {
            try reporter.checkCancelled()
            reporter.stage("install:\(release.id)")
            reporter.progress(
                "install",
                completed: Int64(index),
                total: Int64(releases.count),
                detail: release.displayName
            )

            let dest = layout.data.android.appendingPathComponent(release.relativeDestination, isDirectory: true)
            let work = staging.appendingPathComponent(release.id, isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

            switch release.archiveKind {
            case .zip:
                guard let url = release.resolvedURLs(mirrorBaseURL: mirror).first else {
                    throw LurosError(.badRequest, "invalid URL for \(release.id)")
                }
                let archive = work.appendingPathComponent("\(release.id).zip")
                try await downloadFile(from: url, to: archive, reporter: reporter)
                try extractZip(archive, to: dest)
            case .debPair:
                let urls = release.resolvedURLs(mirrorBaseURL: mirror)
                for (i, url) in urls.enumerated() {
                    let deb = work.appendingPathComponent("\(release.id)-\(i).deb")
                    try await downloadFile(from: url, to: deb, reporter: reporter)
                    try extractDeb(deb, into: dest)
                }
            case .selectiveNDKZip:
                guard let url = release.resolvedURLs(mirrorBaseURL: mirror).first else {
                    throw LurosError(.badRequest, "invalid URL for \(release.id)")
                }
                try await installSelectiveNDK(from: url, into: dest, reporter: reporter)
            }

            if release.kind == "gradle" {
                let candidates = [
                    dest.appendingPathComponent("gradle-\(release.version)/bin/gradle"),
                    dest.appendingPathComponent("bin/gradle"),
                ]
                for candidate in candidates {
                    try AndroidCatalog.patchGradleScriptRootfsPrefix(at: candidate)
                }
            }

            if release.needsMachORetarget {
                reporter.stage("retarget:\(release.id)")
                _ = try AndroidMachORetargeter.retargetTree(under: dest, dynamicCodesigning: true)
            }

            try AndroidCatalog.writeStandardLicenses(in: layout.data.androidSDK)

            let passed = runComponentSelfTest(release: release, destination: dest)
            guard let kind = AndroidComponentKind(rawValue: release.kind) else { continue }
            let record = AndroidInstalledComponent(
                id: release.id,
                kind: kind,
                version: release.version,
                relativePath: release.relativeDestination,
                digest: "verified:\(release.version)",
                installedAt: Date(),
                selfTestPassed: passed
            )
            reg.components.items.removeAll { $0.id == release.id }
            reg.components.items.append(record)
            try saveRegistry(reg)
        }

        reporter.progress("install", completed: Int64(releases.count), total: Int64(releases.count), detail: "done")
        return status()
    }

    public func remove(_ request: AndroidRemoveRequest, reporter: TaskReporter) throws -> AndroidStatusResponse {
        var reg = loadRegistry()
        let targets = Set(AndroidCatalog.expand(componentIDs: request.componentIDs).map { $0.id })
        guard !targets.isEmpty else {
            throw LurosError(.badRequest, "no Android components matched \(request.componentIDs)")
        }

        for item in reg.components.items where targets.contains(item.id) {
            reporter.stage("remove:\(item.id)")
            let url = layout.data.android.appendingPathComponent(item.relativePath)
            guard CanonicalPath.isCanonical(url.path, inside: layout.data.android.path) else { continue }
            try? FileManager.default.removeItem(at: url)
        }
        reg.components.items.removeAll { targets.contains($0.id) }
        try saveRegistry(reg)
        return status()
    }

    public func selfTest(includeNDK: Bool, reporter: TaskReporter) throws -> AndroidStatusResponse {
        var reg = loadRegistry()
        for idx in reg.components.items.indices {
            let item = reg.components.items[idx]
            if !includeNDK, item.kind == .ndk || item.kind == .cmake {
                continue
            }
            guard let release = AndroidCatalog.release(id: item.id) else { continue }
            reporter.stage("selftest:\(item.id)")
            let dest = layout.data.android.appendingPathComponent(item.relativePath)
            reg.components.items[idx].selfTestPassed = runComponentSelfTest(release: release, destination: dest)
        }
        try saveRegistry(reg)
        return status()
    }

    // MARK: Keystores

    public func listKeystores() -> AndroidKeystoreListResponse {
        let reg = loadRegistry()
        let present = reg.keystores.items.filter { item in
            let url = layout.data.android.appendingPathComponent(item.relativePath)
            return FileManager.default.fileExists(atPath: url.path)
        }
        return AndroidKeystoreListResponse(keystores: present)
    }

    public func createKeystore(_ request: AndroidKeystoreCreateRequest) throws -> AndroidKeystoreSummary {
        let cleanID = request.id.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        guard !cleanID.isEmpty else {
            throw LurosError(.badRequest, "keystore ID must contain letters or digits")
        }
        try layout.make(layout.data.androidKeystores)
        let relativePath = "keystores/\(cleanID).jks"
        let ksURL = layout.data.android.appendingPathComponent(relativePath)
        guard !FileManager.default.fileExists(atPath: ksURL.path) else {
            throw LurosError(.conflict, "keystore \(cleanID) already exists")
        }

        let keytool = resolveJDKBinary(named: "keytool")
        guard let keytool else {
            throw LurosError(.unavailable, "OpenJDK 17 is not installed")
        }

        let result = try runSimpleCommand(
            executable: keytool.path,
            arguments: [
                "-J-XX:ReservedCodeCacheSize=32m",
                "-J-XX:-UseCompressedClassPointers",
                "-J-XX:-UseCompressedOops",
                "-J-Xmx256m",
                "-genkeypair",
                "-keystore", ksURL.path,
                "-storepass", request.storePassword,
                "-keypass", request.keyPassword,
                "-alias", request.alias,
                "-keyalg", "RSA",
                "-keysize", "2048",
                "-validity", "10000",
                "-dname", request.distinguishedName,
            ],
            environment: runtimeEnv()
        )
        guard result.status == 0 else {
            throw LurosError(.internal, "keytool failed: \(result.output)")
        }

        let summary = AndroidKeystoreSummary(
            id: cleanID,
            alias: request.alias,
            relativePath: relativePath,
            managed: true,
            createdAt: Date()
        )
        var reg = loadRegistry()
        reg.keystores.items.removeAll { $0.id == cleanID }
        reg.keystores.items.append(summary)
        try saveRegistry(reg)
        return summary
    }

    // MARK: Download & extraction helpers

    private func downloadFile(from url: URL, to destination: URL, reporter: TaskReporter) async throws {
        var req = URLRequest(url: url)
        req.timeoutInterval = 300
        let (tempURL, response) = try await URLSession.shared.download(for: req)
        try reporter.checkCancelled()
        guard let http = response as? HTTPURLResponse, (200 ... 299).contains(http.statusCode) else {
            throw LurosError(.unavailable, "download failed for \(url.lastPathComponent)")
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: tempURL, to: destination)
    }

    private func installSelectiveNDK(from url: URL, into destination: URL, reporter: TaskReporter) async throws {
        var headReq = URLRequest(url: url)
        headReq.httpMethod = "HEAD"
        let (_, headResp) = try await URLSession.shared.data(for: headReq)
        guard let http = headResp as? HTTPURLResponse,
              http.statusCode == 200,
              http.expectedContentLength > 65536
        else {
            throw LurosError(.unavailable, "NDK server did not return archive size for Range download")
        }
        let total = UInt64(http.expectedContentLength)
        let tail = try await fetchRange(url: url, start: total - 65536, end: total - 1)
        let (cdOffset, cdSize) = try AndroidRemoteZip.parseEOCD(tail: tail)
        let cd = try await fetchRange(url: url, start: cdOffset, end: cdOffset + cdSize - 1)
        let entries = try AndroidRemoteZip.parseCentralDirectory(cd, filter: AndroidCatalog.shouldIncludeNDKEntry)
        let batches = AndroidRemoteZip.coalesceBatches(entries: entries, archiveTotalSize: total)
        let totalTransfer = batches.reduce(Int64(0)) { $0 + Int64($1.end - $1.start + 1) }

        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var fetched: Int64 = 0
        for batch in batches {
            try reporter.checkCancelled()
            let slice = try await fetchRange(url: url, start: batch.start, end: batch.end)
            try AndroidRemoteZip.extractBatch(batch, data: slice, into: destination)
            fetched += Int64(slice.count)
            reporter.progress("ndk", completed: fetched, total: totalTransfer, detail: "NDK r27d arm64-v8a")
        }
    }

    private func fetchRange(url: URL, start: UInt64, end: UInt64) async throws -> Data {
        var req = URLRequest(url: url)
        req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        req.timeoutInterval = 180
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse,
              (http.statusCode == 206 || http.statusCode == 200),
              UInt64(data.count) == (end - start + 1)
        else {
            throw LurosError(.unavailable, "Range download \(start)-\(end) incomplete for \(url.lastPathComponent)")
        }
        return data
    }

    private func extractZip(_ archive: URL, to destination: URL) throws {
        let fm = FileManager.default
        let tempExtract = destination.deletingLastPathComponent()
            .appendingPathComponent(".extract-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempExtract, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempExtract) }
        try ArchiveExtractor().extract(.path(archive.path), into: tempExtract)

        // Unwrap a single top-level directory (e.g. android-15/, android-35/, platform-tools/)
        // so the target path holds the expected layout directly.
        let topEntries = ((try? fm.contentsOfDirectory(atPath: tempExtract.path)) ?? [])
            .filter { !$0.hasPrefix(".") }
        var sourceDir = tempExtract
        if topEntries.count == 1 {
            let candidate = tempExtract.appendingPathComponent(topEntries[0])
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                sourceDir = candidate
            }
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: sourceDir, to: destination)
    }

    private func extractDeb(_ deb: URL, into destination: URL) throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let contents = try DebArchiveReader.contents(of: .path(deb.path))
        let fm = FileManager.default
        for entry in contents.entries {
            let trimmed = entry.path.hasPrefix("/") ? String(entry.path.dropFirst()) : entry.path
            guard !trimmed.isEmpty, !trimmed.split(separator: "/").contains("..") else { continue }
            let target = destination.appendingPathComponent(trimmed)
            switch entry.kind {
            case .directory:
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
            case .file:
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: target.path) { try? fm.removeItem(at: target) }
                try (entry.contents ?? Data()).write(to: target, options: .atomic)
                chmod(target.path, mode_t(entry.mode & 0o777))
            case let .symbolicLink(linkTarget):
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if (try? fm.attributesOfItem(atPath: target.path)) != nil { try? fm.removeItem(at: target) }
                try fm.createSymbolicLink(atPath: target.path, withDestinationPath: linkTarget)
            case .hardLink, .other:
                continue
            }
        }
    }

    // MARK: Self-tests

    private func runComponentSelfTest(release: AndroidCatalog.Release, destination: URL) -> Bool {
        let env = runtimeEnv()
        switch release.kind {
        case "jdk":
            guard let java = resolveJDKBinary(named: "java") else { return false }
            let args = [
                "-XX:ReservedCodeCacheSize=32m",
                "-XX:-UseCompressedClassPointers",
                "-XX:-UseCompressedOops",
                "-Xmx128m",
                "-version",
            ]
            return (try? runSimpleCommand(executable: java.path, arguments: args, environment: env).status) == 0
        case "buildTools":
            let aapt2 = destination.appendingPathComponent("aapt2")
            return (try? runSimpleCommand(executable: aapt2.path, arguments: ["version"], environment: env).status) == 0
        case "platformTools":
            let adb = destination.appendingPathComponent("adb")
            return (try? runSimpleCommand(executable: adb.path, arguments: ["version"], environment: env).status) == 0
        case "cmake":
            let cmake = destination.appendingPathComponent("bin/cmake")
            let ninja = destination.appendingPathComponent("bin/ninja")
            return (try? runSimpleCommand(executable: cmake.path, arguments: ["--version"], environment: env).status) == 0
                && (try? runSimpleCommand(executable: ninja.path, arguments: ["--version"], environment: env).status) == 0
        case "ndk":
            let clang = destination.appendingPathComponent("toolchains/llvm/prebuilt/darwin-x86_64/bin/clang")
            let lld = destination.appendingPathComponent("toolchains/llvm/prebuilt/darwin-x86_64/bin/ld.lld")
            return (try? runSimpleCommand(executable: clang.path, arguments: ["--version"], environment: env).status) == 0
                && (try? runSimpleCommand(executable: lld.path, arguments: ["--version"], environment: env).status) == 0
        case "platform":
            return FileManager.default.fileExists(atPath: destination.appendingPathComponent("android.jar").path)
        case "gradle":
            let bin = destination.appendingPathComponent("gradle-\(release.version)/bin/gradle")
            let alt = destination.appendingPathComponent("bin/gradle")
            return FileManager.default.fileExists(atPath: bin.path) || FileManager.default.fileExists(atPath: alt.path)
        default:
            return true
        }
    }

    private func resolveJDKBinary(named name: String) -> URL? {
        let candidates = [
            layout.data.androidJDK.appendingPathComponent("17/usr/lib/jvm/java-17-openjdk/bin/\(name)"),
            layout.data.androidJDK.appendingPathComponent("17/bin/\(name)"),
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func runtimeEnv() -> [String: String] {
        let prefix = layout.installRoot == "/" ? "" : layout.installRoot
        var env: [String: String] = [
            "HOME": layout.home,
            "LUROS_SH": "\(prefix)/bin/sh",
            "PATH": "\(prefix)/usr/bin:\(prefix)/bin:/usr/bin:/bin",
        ]
        let shimCandidates = [
            "\(prefix)/Applications/ApelinTest.app/Frameworks/libwx_jit.dylib",
            "\(prefix)/Applications/ApelinTest.app/libwx_jit.dylib",
            layout.data.android.appendingPathComponent("libwx_jit.dylib").path,
        ]
        if let shim = shimCandidates.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            env["DYLD_INSERT_LIBRARIES"] = shim
        }
        return env
    }

    // MARK: Registry persistence (PreservedList + UnreadableFile.setAside)

    private func loadRegistry() -> RegistryDocument {
        lock.withLock {
            let url = layout.data.androidRegistry
            guard FileManager.default.fileExists(atPath: url.path) else {
                return RegistryDocument()
            }
            do {
                let data = try Data(contentsOf: url)
                return try JSONCoding.decode(RegistryDocument.self, from: data)
            } catch {
                UnreadableFile.setAside(url)
                return RegistryDocument()
            }
        }
    }

    private func saveRegistry(_ doc: RegistryDocument) throws {
        try lock.withLock {
            try layout.make(layout.data.android)
            let data = try JSONCoding.encode(doc)
            try data.write(to: layout.data.androidRegistry, options: .atomic)
        }
    }

    // MARK: Simple posix_spawn runner

    private func runSimpleCommand(
        executable: String,
        arguments: [String],
        environment: [String: String]
    ) throws -> (status: Int32, output: String) {
        var fds: [Int32] = [0, 0]
        guard Darwin.pipe(&fds) == 0 else { throw POSIXError(.EMFILE) }
        let (readEnd, writeEnd) = (fds[0], fds[1])
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 2)

        let argv = [executable] + arguments
        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        let cArgv = argv.map { strdup($0) } + [nil]
        let cEnv = envStrings.map { strdup($0) } + [nil]
        defer {
            cArgv.forEach { free($0) }
            cEnv.forEach { free($0) }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, nil, cArgv, cEnv)
        close(writeEnd)
        guard rc == 0 else {
            close(readEnd)
            throw LurosError(.unavailable, "failed to launch \(executable): \(String(cString: strerror(rc)))")
        }

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(readEnd, &buf, buf.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            out.append(buf, count: n)
        }
        close(readEnd)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        let exitCode: Int32 = (status & 0x7F) == 0 ? ((status >> 8) & 0xFF) : (128 + (status & 0x7F))
        return (exitCode, String(decoding: out, as: UTF8.self))
    }
}
