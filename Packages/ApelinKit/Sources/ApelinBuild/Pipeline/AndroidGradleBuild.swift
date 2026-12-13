import ApelinCore
import ApelinProject
import ApelinProtocol
import Darwin
import Foundation

@_silgen_name("proc_pidpath")
private func androidBuildProcPIDPath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer?, _ size: UInt32) -> Int32

/// 在设备上的 Android 数据目录中解析 OpenJDK、SDK Build-Tools 与 Gradle，
/// 以 argv 运行 Gradle，并把 APK 作为独立格式产物记录；不经过 Debian 打包器。
public enum AndroidGradleBuild {
    public struct SigningCredentials: Sendable {
        public var keystorePath: String
        public var alias: String
        public var storePassword: String
        public var keyPassword: String
        public init(keystorePath: String, alias: String, storePassword: String, keyPassword: String) {
            self.keystorePath = keystorePath
            self.alias = alias
            self.storePassword = storePassword
            self.keyPassword = keyPassword
        }
    }

    public struct Inputs: Sendable {
        public var buildID: String
        public var project: ResolvedAndroidProject
        public var configuration: ConfigurationName
        public var bootstrap: Bootstrap
        public var workDirectory: URL
        public var installRoot: String
        public var home: String
        public var timestamp: Int64
        public var signing: SigningCredentials?

        public init(
            buildID: String,
            project: ResolvedAndroidProject,
            configuration: ConfigurationName,
            bootstrap: Bootstrap,
            workDirectory: URL,
            installRoot: String,
            home: String,
            timestamp: Int64 = Int64(Date().timeIntervalSince1970),
            signing: SigningCredentials? = nil
        ) {
            self.buildID = buildID
            self.project = project
            self.configuration = configuration
            self.bootstrap = bootstrap
            self.workDirectory = workDirectory
            self.installRoot = installRoot
            self.home = home
            self.timestamp = timestamp
            self.signing = signing
        }
    }

    public struct ResolvedRuntime: Sendable {
        public var javaBin: URL
        public var sdkRoot: URL
        public var gradleBin: URL
        public var gradleLauncherJar: URL
        public var gradleVersion: String
        public var buildToolsVersion: String
        public var aapt2: URL
        public var apksignerJar: URL
        public var environment: [String: String]
    }

    public static func run(
        inputs: Inputs,
        store: ProjectStore,
        reporter: BuildReporter,
        cancellation: BuildCancellation
    ) throws -> ArtifactRecord {
        let runtime = try resolveRuntime(dataFolder: store.dataFolder, installRoot: inputs.installRoot, project: inputs.project)
        reporter.stage("check", product: nil)
        let platform = runtime.sdkRoot.appendingPathComponent("platforms/android-\(inputs.project.config.compileSdk)/android.jar")
        guard FileManager.default.isReadableFile(atPath: platform.path) else {
            throw BuildFailure("Android SDK Platform API \(inputs.project.config.compileSdk) 未安装。请先在安卓环境设置中安装对应平台。")
        }
        if inputs.configuration == .release,
           inputs.signing == nil,
           !projectHasOwnReleaseSigning(project: inputs.project)
        {
            throw BuildFailure("Release APK 尚未配置签名。请配置项目签名或先创建安卓密钥库。")
        }
        if inputs.project.config.ndkEnabled, let problem = validateNDKAndCMake(for: inputs.project, sdkRoot: runtime.sdkRoot) {
            throw BuildFailure(problem)
        }
        if pauseLocalAndroidRuntimeIfNeeded(dataFolder: store.dataFolder) {
            reporter.log("已暂停本地 Android 虚拟机以释放 Gradle 构建所需内存；磁盘镜像已保留。")
        }

        try? FileManager.default.removeItem(at: inputs.workDirectory)
        let packageDirectory = inputs.workDirectory.appendingPathComponent("package", isDirectory: true)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        let logURL = inputs.workDirectory.appendingPathComponent("build.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let logHandle = try FileHandle(forWritingTo: logURL)
        defer { try? logHandle.close() }
        let log: (String) -> Void = { line in
            let sanitized = redactSigningOutput(line, signing: inputs.signing)
            reporter.log(sanitized)
            logHandle.write(Data((sanitized + "\n").utf8))
        }

        // SDK 路径通过环境注入，不覆盖或删除用户的 local.properties。
        let initScript = inputs.workDirectory.appendingPathComponent("android-signing.init.gradle")
        if inputs.signing != nil {
            try Data(releaseSigningInitScript.utf8).write(to: initScript, options: .atomic)
        }
        defer { if inputs.signing != nil { try? FileManager.default.removeItem(at: initScript) } }

        let temporaryDirectory = inputs.workDirectory.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)

        // Imported Gradle projects often require local.properties even when the
        // SDK path is also exported in the environment. Create it only for this
        // build and restore/remove it afterwards, because the roothide prefix can
        // change after a reboot and must never persist in the project.
        let localPropertiesURL = inputs.project.root.appendingPathComponent("local.properties")
        let localPropertiesExisted = FileManager.default.fileExists(atPath: localPropertiesURL.path)
        let originalLocalProperties = try? Data(contentsOf: localPropertiesURL)
        if localPropertiesExisted && originalLocalProperties == nil {
            throw BuildFailure("无法读取项目的 local.properties；为保护原文件，已停止构建。")
        }
        if let originalLocalProperties,
           var existing = String(data: originalLocalProperties, encoding: .utf8)
        {
            var replaced = false
            let lines = existing.split(separator: "\n", omittingEmptySubsequences: false).map { raw -> String in
                let line = String(raw)
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("sdk.dir=") {
                    replaced = true
                    return "sdk.dir=\(store.dataFolder.androidSDK.path)"
                }
                return line
            }
            if replaced {
                existing = lines.joined(separator: "\n")
                try Data(existing.utf8).write(to: localPropertiesURL, options: .atomic)
            } else {
                let suffix = existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n"
                let contents = existing + suffix + "sdk.dir=\(store.dataFolder.androidSDK.path)\n"
                try Data(contents.utf8).write(to: localPropertiesURL, options: .atomic)
            }
        } else if localPropertiesExisted {
            throw BuildFailure("无法按 UTF-8 读取项目的 local.properties；为保护原文件，已停止构建。")
        } else {
            try Data("sdk.dir=\(store.dataFolder.androidSDK.path)\n".utf8).write(to: localPropertiesURL, options: .atomic)
        }
        defer {
            if let originalLocalProperties {
                try? originalLocalProperties.write(to: localPropertiesURL, options: .atomic)
            } else if !localPropertiesExisted {
                try? FileManager.default.removeItem(at: localPropertiesURL)
            }
        }

        let profile = savedPerformanceProfile(dataFolder: store.dataFolder)
        let isReleaseR8 = inputs.configuration == .release && projectUsesR8(project: inputs.project)
        let budget = buildBudget(
            profile: profile, processors: ProcessInfo.processInfo.activeProcessorCount,
            physicalMemoryMB: Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024)),
            explicitHeapMB: inputs.project.config.maxHeapMB, isReleaseR8: isReleaseR8
        )
        let variant = inputs.configuration == .debug ? "debug" : "release"
        let module = inputs.project.config.module.replacingOccurrences(of: "/", with: ":")
        let task = ":\(module):assemble\(variant.capitalized)"
        var arguments = [
            task, "--no-daemon", "--console=plain",
            "-Pandroid.aapt2FromMavenOverride=\(runtime.aapt2.path)",
            "-Dorg.gradle.native=false", "-Dorg.gradle.vfs.watch=false",
            "-Dorg.gradle.jvmargs=\(gradleJVMArguments(budget: budget, temporaryDirectory: temporaryDirectory))",
            "-Dkotlin.daemon.enabled=false", "-Pkotlin.compiler.execution.strategy=in-process"
        ]
        if isReleaseR8 || !hasGradleProperty("org.gradle.parallel", in: inputs.project.root) {
            arguments.append("-Dorg.gradle.parallel=false")
        }
        let extra = inputs.project.config.extraGradleArgs ?? []
        let explicitWorkers = extra.contains { $0.hasPrefix("--max-workers") || $0.hasPrefix("-Dorg.gradle.workers.max") }
        if !explicitWorkers, isReleaseR8 || profile == .conservative || !hasGradleProperty("org.gradle.workers.max", in: inputs.project.root) {
            arguments.append("--max-workers=\(budget.maxWorkers)")
        }
        arguments.append(contentsOf: extra)
        if inputs.signing != nil { arguments += ["--init-script", initScript.path] }
        var environment = signingEnvironment(inputs.signing, base: runtime.environment)
        environment["TMPDIR"] = temporaryDirectory.path
        let launcherOptions = "-XX:ReservedCodeCacheSize=32m -XX:-UseCompressedClassPointers -XX:+UseCompressedOops -Xmx128m -XX:MaxMetaspaceSize=96m -Dorg.gradle.native=false -Djava.io.tmpdir=\(temporaryDirectory.path)"
        environment["GRADLE_OPTS"] = launcherOptions
        let launcherArguments = [
            "-XX:ReservedCodeCacheSize=32m", "-XX:-UseCompressedClassPointers", "-XX:+UseCompressedOops",
            "-Xmx128m", "-XX:MaxMetaspaceSize=96m", "-Dorg.gradle.appname=gradle", "-Dorg.gradle.native=false",
            "-Djava.io.tmpdir=\(temporaryDirectory.path)",
            "-classpath", runtime.gradleLauncherJar.path, "org.gradle.launcher.GradleMain"
        ] + arguments
        stopGradleDaemons(
            runtime: runtime,
            workDirectory: inputs.workDirectory,
            environment: environment,
            log: log
        )
        defer {
            if cancellation.isCancelled {
                stopGradleDaemons(
                    runtime: runtime,
                    workDirectory: inputs.workDirectory,
                    environment: environment,
                    log: { _ in }
                )
            }
        }
        reporter.stage("gradle", product: inputs.project.config.module)
        let invocation = ToolInvocation(
            executable: runtime.javaBin.path, arguments: launcherArguments,
            workingDirectory: inputs.project.root.path, environment: environment
        )
        log(invocation.displayLine)
        let result = try ToolRunner.run(
            invocation,
            cancellation: cancellation,
            onLine: log
        )
        guard result.succeeded else {
            let diagnostics = parseDiagnostics(redactSigningOutput(result.output, signing: inputs.signing), projectRoot: inputs.project.root.path)
            diagnostics.forEach(reporter.diagnostic)
            throw BuildFailure("Gradle 构建失败（状态码 \(result.status)）。", diagnostics: diagnostics)
        }
        if cancellation.isCancelled { throw BuildCancelled() }

        reporter.stage("package", product: nil)
        let outputDirectory = inputs.project.root
            .appendingPathComponent(inputs.project.config.module, isDirectory: true)
            .appendingPathComponent("build/outputs/apk/\(variant)", isDirectory: true)
        let apk = try findAPK(in: outputDirectory)
        let staged = packageDirectory.appendingPathComponent(apk.lastPathComponent)
        try FileManager.default.copyItem(at: apk, to: staged)

        reporter.stage("verify", product: nil)
        let bytes = try Data(contentsOf: staged)
        guard bytes.count > 4, bytes[0] == 0x50, bytes[1] == 0x4B else {
            throw BuildFailure("Gradle 输出的文件不是有效 APK。")
        }
        let verify = try ToolRunner.run(
            ToolInvocation(
                executable: runtime.javaBin.path,
                arguments: ["-XX:ReservedCodeCacheSize=32m", "-XX:-UseCompressedClassPointers", "-XX:-UseCompressedOops", "-Xmx256m",
                            "-jar", runtime.apksignerJar.path, "verify", "--verbose", staged.path],
                workingDirectory: inputs.workDirectory.path,
                environment: signingEnvironment(nil, base: runtime.environment)
            ),
            cancellation: cancellation,
            onLine: log
        )
        guard verify.succeeded else { throw BuildFailure("APK 签名验证失败；未登记产物。") }
        let badging = try ToolRunner.run(
            ToolInvocation(executable: runtime.aapt2.path, arguments: ["dump", "badging", staged.path],
                           workingDirectory: inputs.workDirectory.path, environment: runtime.environment),
            cancellation: cancellation
        )
        guard badging.succeeded else { throw BuildFailure("无法读取 APK 的应用标识和版本；未登记产物。") }
        let metadata = try parseAPKBadging(badging.output)
        let verifiedBytes = try Data(contentsOf: staged)
        guard verifiedBytes == bytes else {
            throw BuildFailure("APK 在签名验证期间发生变化；未登记产物。")
        }
        let digest = CanonicalJSON.sha256Tag(verifiedBytes)
        let record = ArtifactRecord(
            version: ArtifactRecord.version,
            artifactID: inputs.buildID,
            buildID: inputs.buildID,
            projectID: inputs.project.projectID,
            configuration: inputs.configuration.rawValue,
            bootstrap: inputs.bootstrap.rawValue,
            path: staged.path,
            digest: digest,
            byteCount: Int64(bytes.count),
            packageID: metadata.packageID,
            packageVersion: metadata.versionName,
            architecture: metadata.architecture,
            format: BuildArtifact.apkFormat,
            buildDigest: digest,
            packagingDigest: digest,
            buildSystem: .android,
            toolchain: nil,
            sdk: nil,
            template: nil,
            products: [],
            dsyms: [],
            log: logURL.path,
            loadCheck: nil,
            createdAt: Date(timeIntervalSince1970: TimeInterval(inputs.timestamp)),
            packageFiles: nil
        )
        try ArtifactStore(store: store).save(record)
        return record
    }

    private static func stopGradleDaemons(
        runtime: ResolvedRuntime,
        workDirectory: URL,
        environment: [String: String],
        log: @escaping (String) -> Void
    ) {
        let arguments = [
            "-XX:ReservedCodeCacheSize=32m",
            "-XX:-UseCompressedClassPointers",
            "-XX:+UseCompressedOops",
            "-Xmx128m",
            "-XX:MaxMetaspaceSize=96m",
            "-Dorg.gradle.appname=gradle",
            "-Dorg.gradle.native=false",
            "-Djava.io.tmpdir=\(workDirectory.appendingPathComponent("tmp", isDirectory: true).path)",
            "-classpath", runtime.gradleLauncherJar.path,
            "org.gradle.launcher.GradleMain",
            "--stop"
        ]
        do {
            let result = try ToolRunner.run(
                ToolInvocation(
                    executable: runtime.javaBin.path,
                    arguments: arguments,
                    workingDirectory: workDirectory.path,
                    environment: environment
                ),
                cancellation: BuildCancellation(),
                onLine: { line in log(line) }
            )
            if !result.succeeded {
                log("停止旧 Gradle daemon 未成功（状态码 \(result.status)），继续使用独立构建。")
            }
        } catch {
            log("无法请求停止旧 Gradle daemon，继续使用独立构建：\(error)")
        }
    }
    public static func resolveRuntime(dataFolder: DataFolder, installRoot: String, project: ResolvedAndroidProject? = nil) throws -> ResolvedRuntime {
        let fm = FileManager.default
        let jdkCandidates = [
            dataFolder.androidJDK.appendingPathComponent("17/bin/java"),
            dataFolder.androidJDK.appendingPathComponent("17/usr/lib/jvm/java-17-openjdk/bin/java")
        ]
        guard let java = jdkCandidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) else {
            throw BuildFailure("OpenJDK 17 未安装。请先在安卓环境设置中安装基础工具链。")
        }
        let defaults = savedDefaultVersions(dataFolder: dataFolder)
        let platforms = installedPlatforms(in: dataFolder.androidSDK)
        guard let compile = project?.config.compileSdk, platforms.contains(compile) else {
            throw BuildFailure("Android SDK Platform API \(project?.config.compileSdk ?? 35) 未安装。")
        }
        let buildTools = installedBuildTools(in: dataFolder.androidSDK)
        guard !buildTools.isEmpty else { throw BuildFailure("Android Build-Tools 未安装。") }
        let selectedBuildTools = try selectVersion(
            requested: project?.config.buildToolsVersion,
            installed: buildTools,
            fallback: defaults["buildTools"],
            autoDetected: project?.autoDetected ?? true,
            kind: "Build-Tools"
        )
        let aapt2 = dataFolder.androidSDK.appendingPathComponent("build-tools/\(selectedBuildTools)/aapt2")
        let apksignerJar = dataFolder.androidSDK.appendingPathComponent("build-tools/\(selectedBuildTools)/lib/apksigner.jar")
        guard fm.isExecutableFile(atPath: aapt2.path), fm.isReadableFile(atPath: apksignerJar.path) else {
            throw BuildFailure("Android Build-Tools 不完整：必须同时提供可执行的 aapt2 和可读取的 apksigner.jar。")
        }
        let gradles = installedGradles(in: dataFolder.androidGradle)
        guard !gradles.isEmpty else { throw BuildFailure("Gradle 未安装。") }
        let selectedGradle = try selectVersion(
            requested: project?.config.gradleVersion,
            installed: gradles,
            fallback: defaults["gradle"],
            autoDetected: project?.autoDetected ?? true,
            kind: "Gradle"
        )
        guard let gradle = gradleBinary(version: selectedGradle, in: dataFolder.androidGradle) else {
            throw BuildFailure("Gradle \(selectedGradle) 的可执行文件不存在。")
        }
        let gradleLib = gradle.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lib", isDirectory: true)
        let launchers = ((try? fm.contentsOfDirectory(atPath: gradleLib.path)) ?? []).filter {
            $0.hasPrefix("gradle-launcher-") && $0.hasSuffix(".jar")
        }.sorted()
        guard launchers.count == 1, let name = launchers.first else {
            throw BuildFailure("Gradle 启动器缺失或存在多个不明确版本。")
        }
        var environment: [String: String]
        do {
            environment = try AndroidToolEnvironment.make(
                dataFolder: dataFolder, installRoot: installRoot,
                home: dataFolder.root.deletingLastPathComponent().deletingLastPathComponent().path
            )
        } catch let error as AndroidToolEnvironmentFailure {
            throw BuildFailure(error.message)
        }
        environment["PATH"] = [
            java.deletingLastPathComponent().path,
            gradle.deletingLastPathComponent().path,
            dataFolder.androidSDK.appendingPathComponent("platform-tools").path,
            environment["PATH"] ?? ""
        ].joined(separator: ":")
        environment["JAVA_HOME"] = java.deletingLastPathComponent().deletingLastPathComponent().path
        return ResolvedRuntime(
            javaBin: java,
            sdkRoot: dataFolder.androidSDK,
            gradleBin: gradle,
            gradleLauncherJar: gradleLib.appendingPathComponent(name),
            gradleVersion: selectedGradle,
            buildToolsVersion: selectedBuildTools,
            aapt2: aapt2,
            apksignerJar: apksignerJar,
            environment: environment
        )
    }

    public static func savedDefaultVersions(dataFolder: DataFolder) -> [String: String] {
        struct Partial: Decodable { var defaultVersions: [String: String]? }
        guard let data = try? Data(contentsOf: dataFolder.androidRegistry) else { return [:] }
        // persisted-read: 构建只读取默认版本，不保存或改写 Android 注册表。
        guard let decoded = try? JSONDecoder().decode(Partial.self, from: data) else { return [:] }
        return decoded.defaultVersions ?? [:]
    }

    public static func installedPlatforms(in sdkRoot: URL) -> [Int] {
        let root = sdkRoot.appendingPathComponent("platforms")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.compactMap { name in
            guard name.hasPrefix("android-"), let api = Int(name.dropFirst(8)) else { return nil }
            return FileManager.default.fileExists(atPath: root.appendingPathComponent("\(name)/android.jar").path) ? api : nil
        }.sorted(by: >)
    }

    public static func installedBuildTools(in sdkRoot: URL) -> [String] {
        let root = sdkRoot.appendingPathComponent("build-tools")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { FileManager.default.fileExists(atPath: root.appendingPathComponent("\($0)/aapt2").path) }
            .sorted(by: versionDescending)
    }

    public static func installedGradles(in gradleRoot: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: gradleRoot.path)) ?? []
        return names.filter { gradleBinary(version: $0, in: gradleRoot) != nil }.sorted(by: versionDescending)
    }

    public static func installedNDKs(in sdkRoot: URL) -> [String] {
        let root = sdkRoot.appendingPathComponent("ndk")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter {
            FileManager.default.fileExists(atPath: root.appendingPathComponent("\($0)/toolchains/llvm/prebuilt/darwin-arm64/bin/clang").path)
                || FileManager.default.fileExists(atPath: root.appendingPathComponent("\($0)/toolchains/llvm/prebuilt/darwin-x86_64/bin/clang").path)
        }.sorted(by: versionDescending)
    }

    public static func installedCMakes(in sdkRoot: URL) -> [String] {
        let root = sdkRoot.appendingPathComponent("cmake")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { FileManager.default.isExecutableFile(atPath: root.appendingPathComponent("\($0)/bin/cmake").path) }
            .sorted(by: versionDescending)
    }

    public static func validateNDKAndCMake(for project: ResolvedAndroidProject, sdkRoot: URL) -> String? {
        let cmakes = installedCMakes(in: sdkRoot)
        if let requested = project.config.cmakeVersion, !cmakes.contains(requested) { return "项目要求 CMake \(requested)，但该版本未安装。" }
        if project.config.cmakeVersion == nil, cmakes.isEmpty { return "NDK 项目需要 CMake，但 CMake 未安装。" }
        let ndks = installedNDKs(in: sdkRoot)
        if let requested = project.config.ndkVersion, !ndks.contains(requested) { return "项目要求 NDK \(requested)，但该版本未安装。" }
        if project.config.ndkVersion == nil, ndks.isEmpty { return "NDK 项目需要 Android NDK，但 NDK 未安装。" }
        return nil
    }

    public static func projectHasOwnReleaseSigning(project: ResolvedAndroidProject) -> Bool {
        for suffix in ["build.gradle.kts", "build.gradle"] {
            guard let text = try? ProjectFiles.read("\(project.config.module)/\(suffix)", in: project.root),
                  let source = String(data: text, encoding: .utf8) else { continue }
            let cleaned = source.split(separator: "\n", omittingEmptySubsequences: false).map { line in
                line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line)
            }.joined(separator: "\n")
            if cleaned.contains("signingConfigs"),
               cleaned.range(of: #"signingConfig\s*(=|\s+signingConfigs\.)"#, options: .regularExpression) != nil { return true }
        }
        return false
    }

    private static func selectVersion(
        requested: String?, installed: [String], fallback: String?, autoDetected: Bool, kind: String
    ) throws -> String {
        if let requested, !requested.isEmpty {
            if installed.contains(requested) { return requested }
            if !autoDetected { throw BuildFailure("项目要求的 \(kind) \(requested) 未安装。") }
        }
        if let fallback, installed.contains(fallback) { return fallback }
        return installed[0]
    }

    private static func gradleBinary(version: String, in root: URL) -> URL? {
        let candidates = [
            root.appendingPathComponent("\(version)/gradle-\(version)/bin/gradle"),
            root.appendingPathComponent("\(version)/bin/gradle")
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private struct LocalRuntimeArbitrationState: Codable {
        var autoPauseDuringBuild: Bool
        var pausedForBuild: Bool
        var pid: Int32?
        var adbPort: Int
        var backendKind: String?
    }

    private static func pauseLocalAndroidRuntimeIfNeeded(dataFolder: DataFolder) -> Bool {
        let stateURL = dataFolder.androidRuntime.appendingPathComponent("state.json")
        guard let data = try? Data(contentsOf: stateURL),
              var state = try? JSONCoding.decode(LocalRuntimeArbitrationState.self, from: data),
              state.autoPauseDuringBuild,
              let pid = state.pid,
              managedRuntimeProcess(pid, backend: state.backendKind, runtimeRoot: dataFolder.androidRuntime)
        else { return false }
        _ = Darwin.kill(pid, SIGTERM)
        for _ in 0 ..< 20 where managedRuntimeProcess(pid, backend: state.backendKind, runtimeRoot: dataFolder.androidRuntime) {
            usleep(50_000)
        }
        if managedRuntimeProcess(pid, backend: state.backendKind, runtimeRoot: dataFolder.androidRuntime) {
            _ = Darwin.kill(pid, SIGKILL)
        }
        state.pid = nil
        state.pausedForBuild = true
        guard let encoded = try? JSONCoding.encode(state) else { return false }
        do {
            try encoded.write(to: stateURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private static func managedRuntimeProcess(_ pid: Int32, backend: String?, runtimeRoot: URL) -> Bool {
        guard pid > 0, Darwin.kill(pid, 0) == 0 else { return false }
        let executable: URL?
        switch backend {
        case "kernarium": executable = runtimeRoot.appendingPathComponent("kernarium/bin/kernarium-android")
        case "qemu": executable = runtimeRoot.appendingPathComponent("qemu/bin/qemu-system-aarch64")
        default: executable = nil
        }
        guard let expected = executable.flatMap({ CanonicalPath.resolve($0.path) }) else { return false }
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = buffer.withUnsafeMutableBufferPointer {
            androidBuildProcPIDPath(pid, UnsafeMutableRawPointer($0.baseAddress!), UInt32($0.count))
        }
        guard count > 0, let actual = CanonicalPath.resolve(String(cString: buffer)) else { return false }
        return actual == expected
    }

    private static func versionDescending(_ lhs: String, _ rhs: String) -> Bool {
        let a = lhs.split(whereSeparator: { $0 == "." || $0 == "-" }).map { Int($0) ?? -1 }
        let b = rhs.split(whereSeparator: { $0 == "." || $0 == "-" }).map { Int($0) ?? -1 }
        for index in 0 ..< max(a.count, b.count) {
            let av = index < a.count ? a[index] : 0
            let bv = index < b.count ? b[index] : 0
            if av != bv { return av > bv }
        }
        return lhs > rhs
    }

    public struct APKMetadata: Sendable, Equatable {
        public let packageID: String
        public let versionName: String
        public let architecture: String
    }

    /// aapt2 以单引号输出已解析的 Manifest 字段；缺少真实身份就拒绝登记。
    public static func parseAPKBadging(_ output: String) throws -> APKMetadata {
        guard let line = output.split(separator: "\n").first(where: { $0.hasPrefix("package: ") }) else {
            throw BuildFailure("APK 未提供应用标识或版本。")
        }
        func value(_ key: String) -> String? {
            guard let start = line.range(of: "\(key)='")?.upperBound,
                  let end = line[start...].firstIndex(of: "'") else { return nil }
            return String(line[start..<end])
        }
        guard let id = value("name"),
              id.range(of: #"^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$"#, options: .regularExpression) != nil,
              let version = [value("versionName"), value("versionCode")].compactMap({ $0 }).first(where: { !$0.isEmpty }),
              version.utf8.count <= 512, !version.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw BuildFailure("APK 的应用标识或版本格式无效。")
        }
        let native = output.split(separator: "\n").first(where: { $0.hasPrefix("native-code:") })
        let abis = native.map { $0.split(separator: "'").enumerated().filter { $0.offset % 2 == 1 }.map { String($0.element) } } ?? []
        return APKMetadata(packageID: id, versionName: version, architecture: abis.isEmpty ? "all" : abis.sorted().joined(separator: ","))
    }

    private static func findAPK(in directory: URL) throws -> URL {
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else {
            throw BuildFailure("未找到 APK 输出目录。")
        }
        let candidates = enumerator.compactMap { item -> URL? in
            guard let url = item as? URL, url.pathExtension == "apk",
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
            return url
        }.sorted { $0.path < $1.path }
        guard let apk = candidates.first else { throw BuildFailure("Gradle 没有生成 APK。") }
        return apk
    }

    private static func parseDiagnostics(_ output: String, projectRoot: String) -> [ProjectDiagnostic] {
        output.split(separator: "\n").compactMap { raw in
            let line = String(raw)
            guard line.contains("e:") || line.lowercased().contains("error") else { return nil }
            return ProjectDiagnostic(code: "gradle.error", severity: .error, message: line, file: line.hasPrefix(projectRoot) ? String(line.dropFirst(projectRoot.count + 1)) : nil)
        }
    }
}
