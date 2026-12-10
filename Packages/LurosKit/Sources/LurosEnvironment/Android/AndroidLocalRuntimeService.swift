import LurosCore
import LurosProject
import LurosProtocol
import Darwin
import Foundation

@_silgen_name("proc_pidinfo")
private func runtimeProcPIDInfo(
    _ pid: Int32,
    _ flavor: Int32,
    _ argument: UInt64,
    _ buffer: UnsafeMutableRawPointer?,
    _ size: Int32
) -> Int32

/// Manages the optional on-device Android ARM64 Virtual Machine (`qemu-system-aarch64`
/// + LineageOS `virtio_arm64only`, or `kernarium-android` UML Linux 6.18 if installed),
/// exposing VNC display (`127.0.0.1:5908`), forwarded ADB (`127.0.0.1:16555`),
/// and 6 GB RAM build arbitration under `Android/runtime/state.json`.
public final class AndroidLocalRuntimeService: @unchecked Sendable {
    public struct PersistedState: Codable, Sendable {
        public var autoPauseDuringBuild: Bool
        public var pausedForBuild: Bool
        public var pid: Int32?
        public var binderPID: Int32?
        public var displayPID: Int32?
        public var adbPort: Int
        public var backendKind: String?

        public init(
            autoPauseDuringBuild: Bool = true,
            pausedForBuild: Bool = false,
            pid: Int32? = nil,
            binderPID: Int32? = nil,
            displayPID: Int32? = nil,
            adbPort: Int = 16555,
            backendKind: String? = nil
        ) {
            self.autoPauseDuringBuild = autoPauseDuringBuild
            self.pausedForBuild = pausedForBuild
            self.pid = pid
            self.binderPID = binderPID
            self.displayPID = displayPID
            self.adbPort = adbPort
            self.backendKind = backendKind
        }
    }

    public let layout: EnvironmentLayout
    private let lock = PthreadLock()

    public init(layout: EnvironmentLayout) {
        self.layout = layout
    }

    public func status() -> AndroidLocalRuntimeStatus {
        lock.withLock {
            snapshotStatusLocked()
        }
    }

    public func control(_ request: AndroidLocalRuntimeControlRequest) throws -> AndroidLocalRuntimeControlResponse {
        switch request.action {
        case .configure:
            return try lock.withLock {
                var st = loadStateLocked()
                if let autoPause = request.autoPauseDuringBuild {
                    st.autoPauseDuringBuild = autoPause
                }
                try saveStateLocked(st)
                return AndroidLocalRuntimeControlResponse(status: snapshotStatusLocked())
            }

        case .start, .resumeAfterBuild:
            return try lock.withLock {
                let paths = resolvePaths()
                var st = loadStateLocked()
                if let existingVM = st.pid, isProcessAlive(existingVM) {
                    st.pausedForBuild = false
                    try saveStateLocked(st)
                    return AndroidLocalRuntimeControlResponse(
                        status: snapshotStatusLocked(),
                        output: "Android ARM64 VM already running (pid \(existingVM), VNC 127.0.0.1:5908, ADB 127.0.0.1:\(st.adbPort)).",
                        exitCode: 0
                    )
                }

                // Clean up any stale helper processes from older runs.
                _ = terminatePIDIfAlive(st.displayPID)
                _ = terminatePIDIfAlive(st.binderPID)
                st.displayPID = nil
                st.binderPID = nil

                try layout.make(layout.data.androidRuntime)
                try? FileManager.default.removeItem(atPath: paths.serialLog.path)

                let vmPID: Int32
                let backendLabel: String
                let summary: String

                if let kernBin = paths.kernariumBin, let kernRoot = paths.kernariumRootfs {
                    var env: [String: String] = [:]
                    if let wx = resolveWXJITDylib() {
                        env["DYLD_INSERT_LIBRARIES"] = wx.path
                    }
                    let kernLib = kernBin.deletingLastPathComponent().deletingLastPathComponent()
                        .appendingPathComponent("lib", isDirectory: true)
                    if FileManager.default.fileExists(atPath: kernLib.path) {
                        env["DYLD_LIBRARY_PATH"] = kernLib.path
                    }
                    var args = [
                        "--vnc-port", "5908",
                        "--adb-port", "\(st.adbPort)",
                        "--rootfs", kernRoot.path,
                        "--ram-mb", "1536",
                        "--serial-log", paths.serialLog.path,
                    ]
                    if let kernel = paths.kernariumKernel {
                        args += ["--kernel", kernel.path]
                    }
                    vmPID = try spawnDaemon(executable: kernBin.path, arguments: args, extraEnvironment: env)
                    backendLabel = "kernarium"
                    summary = "Started Kernarium Linux 6.18 UML Android VM (pid \(vmPID), VNC 127.0.0.1:5908, ADB 127.0.0.1:\(st.adbPort))."
                } else {
                    guard let qemuBin = paths.qemuBin, let uefiCode = paths.uefiCode else {
                        throw LurosError(.unavailable, "QEMU ARM64 VM Engine is not installed. Install it in Settings ▸ Environment ▸ Android.")
                    }
                    guard let vda = paths.vda, let vdb = paths.vdb, let efiVars = paths.efiVars else {
                        throw LurosError(.unavailable, "LineageOS Android ARM64 VM Image is not installed. Download or import UTM-VM-lineage-*.zip in Settings ▸ Environment ▸ Android.")
                    }

                    var env: [String: String] = [:]
                    if let qemuLib = paths.qemuLib {
                        env["DYLD_LIBRARY_PATH"] = qemuLib.path
                    }
                    if let wx = resolveWXJITDylib() {
                        env["DYLD_INSERT_LIBRARIES"] = wx.path
                    }

                    let args: [String] = [
                        "-machine", "virt,gic-version=3",
                        "-cpu", "max,pauth-impdef=on",
                        "-accel", "tcg,tb-size=256,thread=multi",
                        "-m", "1536",
                        "-smp", "4",
                        "-drive", "if=pflash,unit=0,file=\(uefiCode.path),file.locking=off,format=raw,readonly=on",
                        "-drive", "if=pflash,unit=1,file=\(efiVars.path),format=raw",
                        "-device", "virtio-blk-pci,drive=vda,bootindex=0",
                        "-drive", "file=\(vda.path),if=none,id=vda,discard=unmap,detect-zeroes=unmap",
                        "-device", "virtio-blk-pci,drive=vdb,bootindex=1",
                        "-drive", "file=\(vdb.path),if=none,id=vdb,discard=unmap,detect-zeroes=unmap",
                        "-device", "virtio-net-pci,netdev=net0",
                        "-netdev", "user,id=net0,hostfwd=tcp:127.0.0.1:\(st.adbPort)-:5555,hostfwd=tcp:127.0.0.1:16554-:5554",
                        "-device", "virtio-gpu-pci,xres=540,yres=1170",
                        "-device", "qemu-xhci,id=usb-bus",
                        "-device", "usb-tablet,bus=usb-bus.0",
                        "-device", "usb-kbd,bus=usb-bus.0",
                        "-device", "virtio-rng-pci",
                        "-vnc", "127.0.0.1:8",
                        "-serial", "file:\(paths.serialLog.path)",
                    ]

                    vmPID = try spawnDaemon(executable: qemuBin.path, arguments: args, extraEnvironment: env)
                    backendLabel = "qemu"
                    summary = "Started QEMU ARM64 Android VM (pid \(vmPID), VNC 127.0.0.1:5908, ADB 127.0.0.1:\(st.adbPort)). Booting UEFI + Android…"
                }

                usleep(250_000)
                guard isProcessAlive(vmPID) else {
                    let tail = tailRuntimeLog(maxLines: 15)
                    let reason = tail.isEmpty ? "Check Android/runtime/runtime.log for details." : tail
                    throw LurosError(.internal, "Android VM exited right after launch:\n\(reason)")
                }

                st.pid = vmPID
                st.backendKind = backendLabel
                st.pausedForBuild = false
                try saveStateLocked(st)
                let snap = snapshotStatusLocked()
                return AndroidLocalRuntimeControlResponse(status: snap, output: summary, exitCode: 0)
            }

        case .stop, .pauseForBuild:
            return try lock.withLock {
                var st = loadStateLocked()
                let killedVM = terminatePIDIfAlive(st.pid)
                let killedDisplay = terminatePIDIfAlive(st.displayPID)
                let killedBinder = terminatePIDIfAlive(st.binderPID)
                if killedVM { disconnectLocalADBIfAvailable(port: st.adbPort) }
                st.pid = nil
                st.binderPID = nil
                st.displayPID = nil
                st.pausedForBuild = (request.action == .pauseForBuild)
                try saveStateLocked(st)
                let snap = snapshotStatusLocked()
                let summary = st.pausedForBuild
                    ? "Paused Android ARM64 VM for Gradle build (disk images preserved)."
                    : "Stopped Android ARM64 VM (vm_stopped=\(killedVM || killedDisplay || killedBinder))."
                return AndroidLocalRuntimeControlResponse(status: snap, output: summary, exitCode: 0)
            }

        case .launchAPK:
            let apkURL = try resolveAPKURL(
                artifactID: request.artifactID,
                apkPath: request.apkPath,
                projectName: request.projectName
            )
            let (vmAlive, adbPort) = lock.withLock { () -> (Bool, Int) in
                let st = loadStateLocked()
                let alive = st.pid.map { isProcessAlive($0) } ?? false
                return (alive, st.adbPort)
            }
            guard vmAlive else {
                throw LurosError(.unavailable, "Android ARM64 VM is not running. Tap Start first.")
            }

            let adbURL = layout.data.androidSDK.appendingPathComponent("platform-tools/adb")
            guard FileManager.default.isExecutableFile(atPath: adbURL.path) else {
                throw LurosError(.unavailable, "Android Platform-Tools (adb) is not installed. Install Base tools in Settings ▸ Environment ▸ Android.")
            }

            let serial = "127.0.0.1:\(adbPort)"
            _ = runADBCommand(adb: adbURL, arguments: ["connect", serial], timeoutSeconds: 8)

            var booted = false
            for attempt in 0 ..< 6 {
                let check = runADBCommand(
                    adb: adbURL,
                    arguments: ["-s", serial, "shell", "getprop", "sys.boot_completed"],
                    timeoutSeconds: 4
                )
                if check.status == 0,
                   check.output.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
                {
                    booted = true
                    break
                }
                if attempt == 2 {
                    _ = runADBCommand(adb: adbURL, arguments: ["connect", serial], timeoutSeconds: 5)
                }
                sleep(1)
            }

            let snap = status()
            guard booted else {
                let msg = "Android VM is still booting (watch the live VNC screen above). Tap ▶ again once the Android home screen appears."
                return AndroidLocalRuntimeControlResponse(status: snap, output: msg, exitCode: 0)
            }

            let install = runADBCommand(
                adb: adbURL,
                arguments: ["-s", serial, "install", "-r", apkURL.path],
                timeoutSeconds: 90
            )
            var lines: [String] = []
            let installOut = install.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if !installOut.isEmpty { lines.append("[adb install] \(installOut)") }
            guard install.status == 0 else {
                return AndroidLocalRuntimeControlResponse(
                    status: status(),
                    output: lines.isEmpty ? "adb install failed (exit \(install.status))" : lines.joined(separator: "\n"),
                    exitCode: install.status
                )
            }

            if let component = resolveLaunchComponent(apkURL: apkURL) {
                let launch = runADBCommand(
                    adb: adbURL,
                    arguments: ["-s", serial, "shell", "am", "start", "-n", component],
                    timeoutSeconds: 15
                )
                let launchOut = launch.output.trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append("[am start \(component)] \(launchOut)")
                return AndroidLocalRuntimeControlResponse(
                    status: status(),
                    output: lines.joined(separator: "\n"),
                    exitCode: launch.status
                )
            }

            return AndroidLocalRuntimeControlResponse(
                status: status(),
                output: lines.joined(separator: "\n"),
                exitCode: 0
            )

        case .exec:
            let command = request.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !command.isEmpty else {
                throw LurosError(.badRequest, "command is required for exec")
            }
            let (vmAlive, adbPort) = lock.withLock { () -> (Bool, Int) in
                let st = loadStateLocked()
                let alive = st.pid.map { isProcessAlive($0) } ?? false
                return (alive, st.adbPort)
            }
            guard vmAlive else {
                throw LurosError(.unavailable, "Android ARM64 VM is not running.")
            }
            let adbURL = layout.data.androidSDK.appendingPathComponent("platform-tools/adb")
            guard FileManager.default.isExecutableFile(atPath: adbURL.path) else {
                throw LurosError(.unavailable, "adb is not installed.")
            }
            let serial = "127.0.0.1:\(adbPort)"
            _ = runADBCommand(adb: adbURL, arguments: ["connect", serial], timeoutSeconds: 5)
            let res = runADBCommand(adb: adbURL, arguments: ["-s", serial, "shell", command], timeoutSeconds: 30)
            return AndroidLocalRuntimeControlResponse(status: status(), output: res.output, exitCode: res.status)
        }
    }

    /// Invoked by `AndroidGradleBuild` before starting Gradle so 6 GB devices
    /// reclaim VM memory automatically while preserving `Android/runtime/`.
    public static func pauseForGradleBuildIfRunning(dataFolder: DataFolder) -> Bool {
        let stateURL = dataFolder.androidRuntime.appendingPathComponent("state.json")
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return false }
        // persisted-read: runtime state is ephemeral across builds and recreated on start
        guard let data = try? Data(contentsOf: stateURL),
              var doc = try? JSONCoding.decode(PersistedState.self, from: data),
              doc.autoPauseDuringBuild
        else {
            return false
        }

        var stoppedAny = false
        for candidate in [doc.displayPID, doc.pid, doc.binderPID].compactMap({ $0 }) {
            if Darwin.kill(candidate, 0) == 0 {
                _ = Darwin.kill(candidate, SIGTERM)
                stoppedAny = true
            }
        }
        guard stoppedAny else { return false }

        doc.displayPID = nil
        doc.pid = nil
        doc.binderPID = nil
        doc.pausedForBuild = true
        if let encoded = try? JSONCoding.encode(doc) {
            try? encoded.write(to: stateURL, options: .atomic)
        }
        return true
    }

    // MARK: Internals

    private struct ResolvedPaths {
        var qemuBin: URL?
        var qemuLib: URL?
        var uefiCode: URL?
        var vda: URL?
        var vdb: URL?
        var efiVars: URL?
        var kernariumBin: URL?
        var kernariumKernel: URL?
        var kernariumRootfs: URL?
        var serialLog: URL
    }

    private func resolvePaths() -> ResolvedPaths {
        let fm = FileManager.default
        let qemuRoot = layout.data.androidRuntime.appendingPathComponent("qemu", isDirectory: true)
        let qemuBin = qemuRoot.appendingPathComponent("bin/qemu-system-aarch64")
        let qemuLib = qemuRoot.appendingPathComponent("lib", isDirectory: true)
        let uefiCode = qemuRoot.appendingPathComponent("share/qemu/edk2-aarch64-code.fd")

        let vmImageDir = layout.data.androidRuntime.appendingPathComponent("vm-image", isDirectory: true)
        let vda = findFile(named: "vda.qcow2", under: vmImageDir)
        let vdb = findFile(named: "vdb.qcow2", under: vmImageDir)
        let efiVars = findFile(named: "efi_vars.fd", under: vmImageDir)

        let kernRoot = layout.data.androidRuntime.appendingPathComponent("kernarium", isDirectory: true)
        let kernBin = kernRoot.appendingPathComponent("bin/kernarium-android")
        let kernKernelDir = kernRoot.appendingPathComponent("share/kernel", isDirectory: true)
        let kernKernel = fm.fileExists(atPath: kernKernelDir.path) ? kernKernelDir : nil
        let kernRootfsDir = layout.data.androidRuntime.appendingPathComponent("kernarium-rootfs", isDirectory: true)
        let kernRootfs = hasNonEmptyContents(at: kernRootfsDir) ? kernRootfsDir : nil

        return ResolvedPaths(
            qemuBin: fm.isExecutableFile(atPath: qemuBin.path) ? qemuBin : nil,
            qemuLib: fm.fileExists(atPath: qemuLib.path) ? qemuLib : nil,
            uefiCode: fm.fileExists(atPath: uefiCode.path) ? uefiCode : nil,
            vda: vda,
            vdb: vdb,
            efiVars: efiVars,
            kernariumBin: fm.isExecutableFile(atPath: kernBin.path) ? kernBin : nil,
            kernariumKernel: kernKernel,
            kernariumRootfs: kernRootfs,
            serialLog: layout.data.androidRuntime.appendingPathComponent("serial.log")
        )
    }

    private func snapshotStatusLocked() -> AndroidLocalRuntimeStatus {
        let p = resolvePaths()
        var st = loadStateLocked()

        let qemuEngineOK = p.qemuBin != nil && p.uefiCode != nil
        let qemuImageOK = p.vda != nil && p.vdb != nil && p.efiVars != nil
        let kernReady = p.kernariumBin != nil && p.kernariumRootfs != nil
        let engineOK = kernReady ? true : qemuEngineOK
        let rootfsOK = kernReady ? true : qemuImageOK

        if let pid = st.pid, !isProcessAlive(pid) {
            st.pid = nil
        }

        let isLive = (st.pid != nil)
        let state: AndroidLocalRuntimeState = if !(engineOK && rootfsOK) {
            .notInstalled
        } else if isLive {
            .running
        } else if st.pausedForBuild {
            .pausedForBuild
        } else {
            .stopped
        }

        let totalRSS = st.pid.flatMap { residentMemoryBytes(pid: $0) } ?? 0
        let serial: String? = isLive ? "127.0.0.1:\(st.adbPort)" : nil
        let activeBackend = (st.backendKind == "kernarium" || kernReady) ? "Kernarium UML Linux 6.18" : "QEMU ARM64 VM"
        let detail = "\(activeBackend) · VNC :5908 · ADB :\(st.adbPort)"

        return AndroidLocalRuntimeStatus(
            state: state,
            engineInstalled: engineOK,
            rootfsInstalled: rootfsOK,
            highVaArtInstalled: rootfsOK,
            adbSerial: serial,
            adbPort: st.adbPort,
            binderSocketPath: nil,
            pid: st.pid,
            binderPID: nil,
            pausedForBuild: st.pausedForBuild,
            autoPauseDuringBuild: st.autoPauseDuringBuild,
            memoryRSSBytes: totalRSS > 0 ? totalRSS : nil,
            statusDetail: detail
        )
    }

    private var stateURL: URL {
        layout.data.androidRuntime.appendingPathComponent("state.json")
    }

    private func loadStateLocked() -> PersistedState {
        let url = stateURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return PersistedState()
        }
        // persisted-read: runtime state resets cleanly if corrupt
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONCoding.decode(PersistedState.self, from: data)
        else {
            UnreadableFile.setAside(url)
            return PersistedState()
        }
        return decoded
    }

    private func saveStateLocked(_ doc: PersistedState) throws {
        try layout.make(layout.data.androidRuntime)
        let data = try JSONCoding.encode(doc)
        try data.write(to: stateURL, options: .atomic)
    }

    private func isProcessAlive(_ pid: Int32) -> Bool {
        pid > 0 && Darwin.kill(pid, 0) == 0
    }

    @discardableResult
    private func terminatePIDIfAlive(_ pid: Int32?) -> Bool {
        guard let pid, isProcessAlive(pid) else { return false }
        _ = Darwin.kill(pid, SIGTERM)
        for _ in 0 ..< 16 {
            if !isProcessAlive(pid) { return true }
            usleep(50_000)
        }
        _ = Darwin.kill(pid, SIGKILL)
        var st: Int32 = 0
        _ = waitpid(pid, &st, WNOHANG)
        return true
    }

    private func residentMemoryBytes(pid: Int32) -> Int64? {
        var buffer = [UInt8](repeating: 0, count: 96)
        let readBytes = buffer.withUnsafeMutableBytes {
            runtimeProcPIDInfo(pid, 4, 0, $0.baseAddress, 96)
        }
        guard readBytes == 96 else { return nil }
        let rss = buffer.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt64.self) }
        return Int64(rss)
    }

    private func findFile(named fileName: String, under directory: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for case let item as URL in enumerator where item.lastPathComponent == fileName {
            return item
        }
        return nil
    }

    private func hasNonEmptyContents(at directory: URL) -> Bool {
        let entries = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { !$0.hasPrefix(".") }
        return !entries.isEmpty
    }

    private func resolveAPKURL(artifactID: String?, apkPath: String?, projectName: String?) throws -> URL {
        let fm = FileManager.default
        if let artifactID, !artifactID.isEmpty {
            let store = ProjectStore(dataFolder: layout.data)
            let recordURL = store.buildsDirectory
                .appendingPathComponent("artifacts", isDirectory: true)
                .appendingPathComponent("\(artifactID).json")
            // persisted-read: single artifact record lookup for launchAPK; not written back
            if let data = try? Data(contentsOf: recordURL),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let rawPath = json["path"] as? String
            {
                let rebased = BootstrapRootPath.rebased(rawPath, onto: layout.installRoot)
                if let resolved = CanonicalPath.resolve(rebased),
                   resolved.hasSuffix(".apk"),
                   fm.fileExists(atPath: resolved)
                {
                    return URL(fileURLWithPath: resolved)
                }
            }
            throw LurosError(.notFound, "APK file for artifact \(artifactID) is missing")
        }
        if let apkPath, !apkPath.isEmpty {
            guard !CanonicalPath.containsNUL(apkPath),
                  let resolved = CanonicalPath.resolve(apkPath),
                  resolved.hasSuffix(".apk"),
                  fm.fileExists(atPath: resolved)
            else {
                throw LurosError(.notFound, "APK path not found: \(apkPath)")
            }
            return URL(fileURLWithPath: resolved)
        }
        if let projectName, !projectName.isEmpty {
            let projectDir = layout.data.projects.appendingPathComponent(projectName, isDirectory: true)
            for variant in ["debug", "release"] {
                let apkDir = projectDir.appendingPathComponent("app/build/outputs/apk/\(variant)", isDirectory: true)
                let files = (try? fm.contentsOfDirectory(atPath: apkDir.path)) ?? []
                if let apk = files.sorted().first(where: { $0.hasSuffix(".apk") }) {
                    return apkDir.appendingPathComponent(apk)
                }
            }
        }
        throw LurosError(.badRequest, "provide artifactID, apkPath, or projectName with a built APK")
    }

    private func resolveLaunchComponent(apkURL: URL) -> String? {
        guard let aapt2 = resolveLatestAapt2() else { return nil }
        let res = runCapturedCommand(executable: aapt2.path, arguments: ["dump", "badging", apkURL.path], timeoutSeconds: 10)
        guard res.status == 0 else { return nil }
        var pkg: String?
        var activity: String?
        for raw in res.output.split(separator: "\n") {
            let line = String(raw)
            if line.hasPrefix("package:") {
                pkg = extractQuotedAttribute(in: line, key: "name='")
            } else if line.hasPrefix("launchable-activity:") {
                activity = extractQuotedAttribute(in: line, key: "name='")
            }
        }
        guard let pkg, let activity, !pkg.isEmpty, !activity.isEmpty else { return nil }
        let fqAct = activity.hasPrefix(".") ? "\(pkg)\(activity)" : activity
        return "\(pkg)/\(fqAct)"
    }

    private func extractQuotedAttribute(in line: String, key: String) -> String? {
        guard let startRange = line.range(of: key) else { return nil }
        let rest = line[startRange.upperBound...]
        guard let endIdx = rest.firstIndex(of: "'") else { return nil }
        return String(rest[..<endIdx])
    }

    private func resolveLatestAapt2() -> URL? {
        let fm = FileManager.default
        let dir = layout.data.androidSDK.appendingPathComponent("build-tools", isDirectory: true)
        let versions = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted(by: >)
        for v in versions {
            let candidate = dir.appendingPathComponent("\(v)/aapt2")
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    private func resolveWXJITDylib() -> URL? {
        let fm = FileManager.default
        let prefix = layout.installRoot == "/" ? "" : layout.installRoot
        let candidates = [
            URL(fileURLWithPath: "\(prefix)/Applications/ApelinTest.app/Frameworks/libwx_jit.dylib"),
            URL(fileURLWithPath: "\(prefix)/Applications/ApelinTest.app/Frameworks/libwx_jit.dylib"),
            URL(fileURLWithPath: "\(prefix)/Applications/ApelinTest.app/libwx_jit.dylib"),
            layout.data.android.appendingPathComponent("libwx_jit.dylib"),
        ]
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    private func tailRuntimeLog(maxLines: Int) -> String {
        let logURL = layout.data.androidRuntime.appendingPathComponent("runtime.log")
        guard let raw = try? String(contentsOf: logURL, encoding: .utf8) else { return "" }
        return raw.split(separator: "\n", omittingEmptySubsequences: false).suffix(maxLines).joined(separator: "\n")
    }

    private func spawnDaemon(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String] = [:]
    ) throws -> Int32 {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        let logURL = layout.data.androidRuntime.appendingPathComponent("runtime.log")
        posix_spawn_file_actions_addopen(&actions, 1, logURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)

        let prefix = layout.installRoot == "/" ? "" : layout.installRoot
        var env: [String: String] = [
            "HOME": layout.home,
            "PATH": "\(prefix)/usr/bin:\(prefix)/bin:/usr/bin:/bin",
        ]
        for (k, v) in extraEnvironment {
            env[k] = v
        }
        let argv = [executable] + arguments
        let envStrings = env.map { "\($0.key)=\($0.value)" }
        let cArgv = argv.map { strdup($0) } + [nil]
        let cEnv = envStrings.map { strdup($0) } + [nil]
        defer {
            cArgv.forEach { free($0) }
            cEnv.forEach { free($0) }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, nil, cArgv, cEnv)
        guard rc == 0 else {
            throw LurosError(.unavailable, "failed to launch \(executable): \(String(cString: strerror(rc)))")
        }
        return pid
    }

    private func disconnectLocalADBIfAvailable(port: Int) {
        let adbURL = layout.data.androidSDK.appendingPathComponent("platform-tools/adb")
        guard FileManager.default.isExecutableFile(atPath: adbURL.path) else { return }
        _ = runADBCommand(adb: adbURL, arguments: ["disconnect", "127.0.0.1:\(port)"], timeoutSeconds: 5)
    }

    private func runADBCommand(adb: URL, arguments: [String], timeoutSeconds: Int) -> (status: Int32, output: String) {
        var extraEnv: [String: String] = [:]
        if let wx = resolveWXJITDylib() {
            extraEnv["DYLD_INSERT_LIBRARIES"] = wx.path
        }
        return runCapturedCommand(
            executable: adb.path,
            arguments: arguments,
            timeoutSeconds: timeoutSeconds,
            extraEnvironment: extraEnv
        )
    }

    private func runCapturedCommand(
        executable: String,
        arguments: [String],
        timeoutSeconds: Int,
        extraEnvironment: [String: String] = [:]
    ) -> (status: Int32, output: String) {
        var fds: [Int32] = [0, 0]
        guard Darwin.pipe(&fds) == 0 else { return (-1, "pipe failed") }
        let (readEnd, writeEnd) = (fds[0], fds[1])
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 2)

        let prefix = layout.installRoot == "/" ? "" : layout.installRoot
        var env: [String: String] = [
            "HOME": layout.home,
            "ADB_SERVER_SOCKET": "tcp:127.0.0.1:15038",
            "ANDROID_USER_HOME": layout.data.android.appendingPathComponent(".android").path,
            "PATH": "\(prefix)/usr/bin:\(prefix)/bin:/usr/bin:/bin",
        ]
        for (k, v) in extraEnvironment {
            env[k] = v
        }
        let argv = [executable] + arguments
        let envStrings = env.map { "\($0.key)=\($0.value)" }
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
            return (-1, "failed to launch \(executable): \(String(cString: strerror(rc)))")
        }

        _ = fcntl(readEnd, F_SETFL, O_NONBLOCK)
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        var status: Int32 = 0
        var exited = false

        while Date() < deadline {
            while true {
                let n = Darwin.read(readEnd, &buf, buf.count)
                if n > 0 {
                    out.append(buf, count: n)
                } else {
                    break
                }
            }
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid {
                exited = true
                break
            }
            usleep(20_000)
        }

        if !exited {
            _ = Darwin.kill(pid, SIGKILL)
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
            out.append(Data("\n[apelintest] command timed out after \(timeoutSeconds)s\n".utf8))
        } else {
            while true {
                let n = Darwin.read(readEnd, &buf, buf.count)
                if n > 0 {
                    out.append(buf, count: n)
                } else {
                    break
                }
            }
        }
        close(readEnd)

        let exitCode: Int32 = !exited ? 124
            : ((status & 0x7F) == 0 ? ((status >> 8) & 0xFF) : (128 + (status & 0x7F)))
        return (exitCode, String(decoding: out, as: UTF8.self))
    }
}
