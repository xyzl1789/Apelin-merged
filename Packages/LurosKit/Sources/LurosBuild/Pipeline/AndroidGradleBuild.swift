import LurosCore
import LurosProject
import LurosProtocol
import Darwin
import Foundation

/// Builds a standard Android Gradle project (`kind: "android"` or an imported
/// repository containing `settings.gradle(.kts)`) on-device via OpenJDK 17 +
/// `libwx_jit.dylib` + Gradle 8.7 + retargeted `aapt2` / CMake / NDK, verifies
/// the produced APK with `apksigner`, and records an `ArtifactRecord` with
/// `format == BuildArtifact.apkFormat` (`"apk"`).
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

    public static func run(
        inputs: Inputs,
        store: ProjectStore,
        reporter: BuildReporter,
        cancellation: BuildCancellation
    ) throws -> ArtifactRecord {
        let projectLease = try ProjectWorkspaceLock.wait(
            root: inputs.project.root,
            cancelled: { cancellation.isCancelled },
            waiting: { reporter.log("Waiting for active project edits to finish.") }
        )
        defer { projectLease.finish() }

        let dataFolder = store.dataFolder
        let runtime = try resolveRuntime(dataFolder: dataFolder, installRoot: inputs.installRoot)

        reporter.stage("check", product: nil)
        if inputs.project.config.ndkEnabled {
            let cmakeBin = runtime.sdkRoot.appendingPathComponent("cmake/3.22.1/bin/cmake")
            let ndkDir = runtime.sdkRoot.appendingPathComponent("ndk/27.3.13750724")
            guard FileManager.default.fileExists(atPath: cmakeBin.path),
                  FileManager.default.fileExists(atPath: ndkDir.path)
            else {
                throw BuildFailure("Android NDK/CMake is not installed. Install the NDK component in Settings ▸ Environment ▸ Android.")
            }
        }

        BuildCleanup.prune(
            projectID: inputs.project.projectID,
            keeping: inputs.buildID,
            in: store.buildsDirectory,
            log: { reporter.log($0) }
        )

        let work = inputs.workDirectory
        let packagesDir = work.appendingPathComponent("package", isDirectory: true)
        let tmpDir = work.appendingPathComponent("tmp", isDirectory: true)
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: packagesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let logURL = work.appendingPathComponent("build.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let logHandle = try? FileHandle(forWritingTo: logURL)
        defer { try? logHandle?.close() }
        let log = { (line: String) in
            reporter.log(line)
            logHandle?.write(Data((line + "\n").utf8))
        }

        // Write local.properties outside git tracking (ignored via .git/info/exclude).
        AndroidProject.appendGitExcludes(in: inputs.project.root)
        let localPropsURL = inputs.project.root.appendingPathComponent("local.properties")
        try Data("sdk.dir=\(runtime.sdkRoot.path)\n".utf8).write(to: localPropsURL, options: .atomic)

        let taskName = inputs.configuration == .debug
            ? ":\(inputs.project.config.module):assembleDebug"
            : ":\(inputs.project.config.module):assembleRelease"

        var args: [String] = [
            taskName,
            "--no-daemon",
            "--console=plain",
            "-Dorg.gradle.native=false",
            "-Dorg.gradle.vfs.watch=false",
            "-Dkotlin.daemon.enabled=false",
            "-Dkotlin.compiler.execution.strategy=in-process",
            "-Pandroid.aapt2FromMavenOverride=\(runtime.aapt2.path)",
        ]

        // Inject Release signing via a temporary init script in work/tmp so
        // credentials never touch the project directory or git history.
        var initScriptURL: URL?
        if inputs.configuration == .release, let signing = inputs.signing {
            let script = tmpDir.appendingPathComponent("apelintest-release-signing.init.gradle")
            try Data(releaseSigningInitScript().utf8).write(to: script, options: .atomic)
            args.append(contentsOf: ["--init-script", script.path])
            initScriptURL = script
            _ = signing
        }
        defer {
            if let initScriptURL {
                try? FileManager.default.removeItem(at: initScriptURL)
            }
        }

        if let extra = inputs.project.config.extraGradleArgs {
            args.append(contentsOf: extra)
        }

        var env = runtime.environment(tmpDir: tmpDir)
        if inputs.configuration == .release, let signing = inputs.signing {
            env["LUROS_ANDROID_KEYSTORE"] = signing.keystorePath
            env["LUROS_ANDROID_KEY_ALIAS"] = signing.alias
            env["LUROS_ANDROID_STORE_PASS"] = signing.storePassword
            env["LUROS_ANDROID_KEY_PASS"] = signing.keyPassword
        }

        reporter.stage("gradle", product: inputs.project.config.module)
        let invocation = ToolInvocation(
            executable: runtime.gradleBin.path,
            arguments: args,
            workingDirectory: inputs.project.root.path,
            environment: env
        )
        log("$ \(invocation.displayLine)")
        let result = try ToolRunner.run(invocation, cancellation: cancellation, onLine: log)
        let diagnostics = parseDiagnostics(result.output, projectRoot: inputs.project.root.path)
        diagnostics.forEach { reporter.diagnostic($0) }
        guard result.succeeded else {
            throw BuildFailure("Gradle \(taskName) failed with status \(result.status)", diagnostics: diagnostics)
        }
        if cancellation.isCancelled {
            throw BuildCancelled()
        }

        reporter.stage("package", product: nil)
        let variant = inputs.configuration == .debug ? "debug" : "release"
        let apkSearchDir = inputs.project.root
            .appendingPathComponent(inputs.project.config.module, isDirectory: true)
            .appendingPathComponent("build/outputs/apk/\(variant)", isDirectory: true)
        let builtAPK = try findAPK(in: apkSearchDir)
        let stagedAPK = packagesDir.appendingPathComponent(builtAPK.lastPathComponent)
        try FileManager.default.copyItem(at: builtAPK, to: stagedAPK)

        reporter.stage("verify", product: nil)
        if FileManager.default.fileExists(atPath: runtime.apksignerJar.path) {
            let verifyInvocation = ToolInvocation(
                executable: runtime.javaBin.path,
                arguments: [
                    "-XX:ReservedCodeCacheSize=32m",
                    "-XX:-UseCompressedClassPointers",
                    "-XX:-UseCompressedOops",
                    "-Xmx256m",
                    "-jar", runtime.apksignerJar.path,
                    "verify", "--verbose", stagedAPK.path,
                ],
                workingDirectory: work.path,
                environment: env
            )
            let verifyResult = try ToolRunner.run(verifyInvocation, cancellation: cancellation, onLine: log)
            guard verifyResult.succeeded else {
                throw BuildFailure("APK signature verification failed (apksigner status \(verifyResult.status))")
            }
        }

        let badging = readAPKBadging(aapt2: runtime.aapt2, apk: stagedAPK, env: env, workDir: work, cancellation: cancellation)
        let packageID = badging.packageID ?? inputs.project.config.applicationId
        let version = badging.versionName ?? "1.0.0"

        let apkData = try Data(contentsOf: stagedAPK)
        let digest = CanonicalJSON.sha256Tag(apkData)
        let byteCount = Int64(apkData.count)

        let record = ArtifactRecord(
            version: ArtifactRecord.version,
            artifactID: inputs.buildID,
            buildID: inputs.buildID,
            projectID: inputs.project.projectID,
            configuration: inputs.configuration.rawValue,
            bootstrap: inputs.bootstrap.rawValue,
            path: stagedAPK.path,
            digest: digest,
            byteCount: byteCount,
            packageID: packageID,
            packageVersion: version,
            architecture: "arm64-v8a",
            format: BuildArtifact.apkFormat,
            buildDigest: digest,
            packagingDigest: digest,
            buildSystem: .external,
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

    // MARK: Runtime environment

    public struct ResolvedRuntime: Sendable {
        public let javaHome: URL
        public let javaBin: URL
        public let sdkRoot: URL
        public let gradleBin: URL
        public let gradleHome: URL
        public let aapt2: URL
        public let apksignerJar: URL
        public let shimDylib: URL?
        public let shellPath: String
        public let installRoot: String

        public func environment(tmpDir: URL) -> [String: String] {
            let heapMB = recommendedHeapMB()
            var env: [String: String] = [
                "JAVA_HOME": javaHome.path,
                "ANDROID_HOME": sdkRoot.path,
                "ANDROID_SDK_ROOT": sdkRoot.path,
                "GRADLE_USER_HOME": gradleHome.path,
                "LUROS_SH": shellPath,
                "TMPDIR": tmpDir.path,
                "HOME": gradleHome.deletingLastPathComponent().path,
                "GRADLE_OPTS": "-XX:ReservedCodeCacheSize=64m -XX:-UseCompressedClassPointers -XX:-UseCompressedOops -Xmx\(heapMB)m -Dorg.gradle.native=false -Djava.io.tmpdir=\(tmpDir.path)",
            ]
            let prefix = installRoot == "/" ? "" : installRoot
            env["PATH"] = [
                javaHome.appendingPathComponent("bin").path,
                sdkRoot.appendingPathComponent("platform-tools").path,
                "\(prefix)/usr/bin",
                "\(prefix)/bin",
                "/usr/bin",
                "/bin",
            ].joined(separator: ":")
            if let shimDylib {
                env["DYLD_INSERT_LIBRARIES"] = shimDylib.path
            }
            return env
        }

        private func recommendedHeapMB() -> Int {
            let gib = ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024)
            if gib >= 8 { return 1024 }
            if gib >= 6 { return 768 }
            return 512
        }
    }

    public static func resolveRuntime(dataFolder: DataFolder, installRoot: String) throws -> ResolvedRuntime {
        let fm = FileManager.default
        let javaHome = dataFolder.androidJDK.appendingPathComponent("17/usr/lib/jvm/java-17-openjdk", isDirectory: true)
        let altJavaHome = dataFolder.androidJDK.appendingPathComponent("17", isDirectory: true)
        let resolvedJavaHome = fm.fileExists(atPath: javaHome.appendingPathComponent("bin/java").path)
            ? javaHome
            : altJavaHome
        let javaBin = resolvedJavaHome.appendingPathComponent("bin/java")
        guard fm.fileExists(atPath: javaBin.path) else {
            throw BuildFailure("OpenJDK 17 is not installed. Install the Android Base Suite in Settings ▸ Environment ▸ Android.")
        }

        let sdkRoot = dataFolder.androidSDK
        let aapt2 = sdkRoot.appendingPathComponent("build-tools/35.0.1/aapt2")
        guard fm.fileExists(atPath: aapt2.path) else {
            throw BuildFailure("Android Build-Tools 35.0.1 is not installed. Install the Android Base Suite in Settings ▸ Environment ▸ Android.")
        }
        let apksignerJar = sdkRoot.appendingPathComponent("build-tools/35.0.1/lib/apksigner.jar")

        let gradleBin = dataFolder.androidGradle.appendingPathComponent("8.7/gradle-8.7/bin/gradle")
        let altGradleBin = dataFolder.androidGradle.appendingPathComponent("8.7/bin/gradle")
        let resolvedGradle = fm.fileExists(atPath: gradleBin.path) ? gradleBin : altGradleBin
        guard fm.fileExists(atPath: resolvedGradle.path) else {
            throw BuildFailure("Gradle 8.7 is not installed. Install the Android Base Suite in Settings ▸ Environment ▸ Android.")
        }

        let prefix = installRoot == "/" ? "" : installRoot
        let shellCandidates = ["\(prefix)/bin/sh", "\(prefix)/usr/bin/sh", "/bin/sh"]
        let shellPath = shellCandidates.first { fm.isExecutableFile(atPath: $0) } ?? "\(prefix)/bin/sh"

        let shimCandidates: [URL] = [
            URL(fileURLWithPath: "\(prefix)/Applications/ApelinTest.app/Frameworks/libwx_jit.dylib"),
            URL(fileURLWithPath: "\(prefix)/Applications/ApelinTest.app/libwx_jit.dylib"),
            dataFolder.android.appendingPathComponent("libwx_jit.dylib"),
        ]
        let shim = shimCandidates.first { fm.fileExists(atPath: $0.path) }

        return ResolvedRuntime(
            javaHome: resolvedJavaHome,
            javaBin: javaBin,
            sdkRoot: sdkRoot,
            gradleBin: resolvedGradle,
            gradleHome: dataFolder.androidGradleHome,
            aapt2: aapt2,
            apksignerJar: apksignerJar,
            shimDylib: shim,
            shellPath: shellPath,
            installRoot: installRoot
        )
    }

    // MARK: Helpers

    private static func findAPK(in directory: URL) throws -> URL {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let apks = names.filter { $0.hasSuffix(".apk") }.sorted()
        guard let first = apks.first else {
            throw BuildFailure("Gradle finished without writing an .apk into \(directory.lastPathComponent)")
        }
        return directory.appendingPathComponent(first)
    }

    private static func readAPKBadging(
        aapt2: URL,
        apk: URL,
        env: [String: String],
        workDir: URL,
        cancellation: BuildCancellation
    ) -> (packageID: String?, versionName: String?) {
        let invocation = ToolInvocation(
            executable: aapt2.path,
            arguments: ["dump", "badging", apk.path],
            workingDirectory: workDir.path,
            environment: env
        )
        guard let result = try? ToolRunner.run(invocation, cancellation: cancellation), result.succeeded else {
            return (nil, nil)
        }
        guard let line = result.output.split(separator: "\n").first(where: { $0.hasPrefix("package:") }) else {
            return (nil, nil)
        }
        func extract(_ key: String) -> String? {
            guard let range = line.range(of: "\(key)='") else { return nil }
            let rest = line[range.upperBound...]
            guard let end = rest.firstIndex(of: "'") else { return nil }
            return String(rest[..<end])
        }
        return (extract("name"), extract("versionName"))
    }

    /// Parses kotlinc (`e: file:///path:line:col msg`), javac/clang (`path:line:col: error: msg`),
    /// and CMake errors into structured `ProjectDiagnostic` items.
    public static func parseDiagnostics(_ output: String, projectRoot: String) -> [ProjectDiagnostic] {
        var diagnostics: [ProjectDiagnostic] = []
        for rawLine in output.split(separator: "\n") {
            let line = String(rawLine)
            if line.hasPrefix("e: ") || line.hasPrefix("w: ") {
                let severity: DiagnosticSeverity = line.hasPrefix("e: ") ? .error : .warning
                let body = String(line.dropFirst(3))
                if body.hasPrefix("file://") {
                    let stripped = String(body.dropFirst("file://".count))
                    let parts = stripped.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
                    if parts.count >= 3 {
                        let path = relativePath(String(parts[0]), projectRoot: projectRoot)
                        let lineNum = Int(parts[1])
                        let rest = parts.count >= 4 ? String(parts[3]).trimmingCharacters(in: .whitespaces) : String(parts[2])
                        diagnostics.append(ProjectDiagnostic(
                            code: "android.kotlinc",
                            severity: severity,
                            message: rest,
                            file: path,
                            line: lineNum
                        ))
                        continue
                    }
                }
                diagnostics.append(ProjectDiagnostic(
                    code: "android.kotlinc",
                    severity: severity,
                    message: body
                ))
            } else if line.contains("CMake Error") {
                diagnostics.append(ProjectDiagnostic(
                    code: "android.cmake",
                    severity: .error,
                    message: line.trimmingCharacters(in: .whitespaces)
                ))
            }
        }
        return diagnostics
    }

    private static func relativePath(_ path: String, projectRoot: String) -> String {
        if path.hasPrefix(projectRoot + "/") {
            return String(path.dropFirst(projectRoot.count + 1))
        }
        return path
    }

    private static func releaseSigningInitScript() -> String {
        """
        gradle.projectsEvaluated {
            allprojects {
                def ks = System.getenv("LUROS_ANDROID_KEYSTORE")
                def alias = System.getenv("LUROS_ANDROID_KEY_ALIAS")
                def sp = System.getenv("LUROS_ANDROID_STORE_PASS")
                def kp = System.getenv("LUROS_ANDROID_KEY_PASS")
                if (ks && alias && sp && kp && plugins.hasPlugin("com.android.application")) {
                    android {
                        signingConfigs {
                            lurosRelease {
                                storeFile file(ks)
                                storePassword sp
                                keyAlias alias
                                keyPassword kp
                            }
                        }
                        buildTypes {
                            release {
                                signingConfig signingConfigs.lurosRelease
                            }
                        }
                    }
                }
            }
        }
        """
    }
}
