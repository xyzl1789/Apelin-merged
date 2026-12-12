import ApelinCore
import ApelinProject
import ApelinProtocol
import ApelinToolchain
import Darwin
import Foundation

@_silgen_name("proc_pidpath")
private func androidRuntimeProcPath(_ pid: Int32, _ buffer: UnsafeMutableRawPointer?, _ size: UInt32) -> Int32

@_silgen_name("proc_pidinfo")
private func androidRuntimeProcPIDInfo(
    _ pid: Int32,
    _ flavor: Int32,
    _ argument: UInt64,
    _ buffer: UnsafeMutableRawPointer?,
    _ size: Int32
) -> Int32

/// 可选 Android ARM64 虚拟机运行时控制器。运行镜像和状态只保存在 Android 数据目录。
public final class AndroidLocalRuntimeService: @unchecked Sendable {
    public struct PersistedState: Codable, Sendable {
        public var autoPauseDuringBuild: Bool
        public var pausedForBuild: Bool
        public var pid: Int32?
        public var adbPort: Int
        public var backendKind: String?

        public init(autoPauseDuringBuild: Bool = true, pausedForBuild: Bool = false, pid: Int32? = nil, adbPort: Int = 15555, backendKind: String? = nil) {
            self.autoPauseDuringBuild = autoPauseDuringBuild
            self.pausedForBuild = pausedForBuild
            self.pid = pid
            self.adbPort = adbPort
            self.backendKind = backendKind
        }
    }

    public let layout: EnvironmentLayout
    private let lock = PthreadLock()
    private var stateUnreadable = false
    public static let requiredEFIVarsBytes: UInt64 = 64 * 1024 * 1024
    static let qemuVNCPort: UInt16 = 5900
    static let qemuVNCStartupTimeoutSeconds: TimeInterval = 15
    static let qemuVirtioNetworkDeviceArgument = "virtio-net-pci,netdev=net0,romfile="
    // iOS 上使用 QEMU 自带的双映射 JIT；单映射与 W^X shim 会在首条固件指令处停滞。
    static let qemuTCGAcceleratorArgument = "tcg,tb-size=256,thread=multi,split-wx=on"
    static let qemuKeymapText = """
    # Android ARM64 预览键盘映射，由宿主启动前补齐。
    Escape 0x01
    Return 0x1c
    BackSpace 0x0e
    Tab 0x0f
    space 0x39
    Home 0xc7
    End 0xcf
    Up 0xc8
    Down 0xd0
    Left 0xcb
    Right 0xcd
    Prior 0xc9
    Next 0xd1
    Insert 0xd2
    Delete 0xd3
    """

    public init(layout: EnvironmentLayout) { self.layout = layout }

    /// QEMU virt 的第二块 pflash 必须是完整的 64 MiB UEFI NVRAM。
    /// 已导入的模板可能只有有效前缀，启动前补齐剩余的零字节。
    static func prepareEFIVars(at url: URL) throws {
        let descriptor = url.path.withCString { Darwin.open($0, O_RDWR | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else {
            throw ApelinError(.unavailable, "无法安全打开 UEFI NVRAM 文件：\(String(cString: strerror(errno)))")
        }
        defer { _ = Darwin.close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size >= 0 else {
            throw ApelinError(.badRequest, "UEFI NVRAM 文件不是普通文件")
        }
        guard metadata.st_size <= off_t(requiredEFIVarsBytes) else {
            throw ApelinError(.badRequest, "UEFI NVRAM 文件超过 QEMU 要求的 64 MiB")
        }
        guard metadata.st_size < off_t(requiredEFIVarsBytes) else { return }
        guard ftruncate(descriptor, off_t(requiredEFIVarsBytes)) == 0 else {
            throw ApelinError(.unavailable, "无法扩展 UEFI NVRAM 文件：\(String(cString: strerror(errno)))")
        }
    }

    private static func efiVarsSizeIfRegular(at url: URL) -> UInt64? {
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size >= 0 else { return nil }
        return UInt64(metadata.st_size)
    }

    static func isUsableEFIVars(at url: URL) -> Bool {
        guard let size = efiVarsSizeIfRegular(at: url) else { return false }
        return size <= requiredEFIVarsBytes
    }

    static func isValidEFIVars(at url: URL) -> Bool {
        efiVarsSizeIfRegular(at: url) == requiredEFIVarsBytes
    }

    static func prepareQEMUKeymap(at qemuRoot: URL) throws {
        let keymaps = qemuRoot
            .appendingPathComponent("share/qemu", isDirectory: true)
            .appendingPathComponent("keymaps", isDirectory: true)
        try FileManager.default.createDirectory(at: keymaps, withIntermediateDirectories: true)
        let keymap = keymaps.appendingPathComponent("en-us")
        var metadata = stat()
        if lstat(keymap.path, &metadata) == 0 {
            guard metadata.st_mode & S_IFMT == S_IFREG else {
                throw ApelinError(.badRequest, "QEMU en-us 键盘映射不是普通文件")
            }
            return
        }
        guard errno == ENOENT else {
            throw ApelinError(.unavailable, "无法检查 QEMU en-us 键盘映射：\(String(cString: strerror(errno)))")
        }
        try Data(qemuKeymapText.utf8).write(to: keymap, options: .atomic)
        guard chmod(keymap.path, 0o644) == 0 else {
            try? FileManager.default.removeItem(at: keymap)
            throw ApelinError(.unavailable, "无法设置 QEMU 键盘映射权限：\(String(cString: strerror(errno)))")
        }
    }

    public func status() -> AndroidLocalRuntimeStatus { lock.withLock { snapshotLocked() } }

    public func control(_ request: AndroidLocalRuntimeControlRequest) throws -> AndroidLocalRuntimeControlResponse {
        switch request.action {
        case .configure:
            return try lock.withLock {
                var state = loadStateLocked()
                if let enabled = request.autoPauseDuringBuild { state.autoPauseDuringBuild = enabled }
                try saveStateLocked(state)
                return AndroidLocalRuntimeControlResponse(status: snapshotLocked())
            }
        case .start, .resumeAfterBuild:
            return try start()
        case .stop, .pauseForBuild:
            return try stop(paused: request.action == .pauseForBuild)
        case .exec:
            let command = request.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !command.isEmpty else { throw ApelinError(.badRequest, "执行命令不能为空") }
            let state = lock.withLock { loadStateLocked() }
            guard let pid = state.pid, isManagedProcess(pid, backend: state.backendKind) else {
                throw ApelinError(.unavailable, "Android 虚拟机当前未运行")
            }
            let adb = try resolveADB()
            let serial = "127.0.0.1:\(state.adbPort)"
            _ = runCaptured(adb.path, ["connect", serial], timeout: 5)
            let result = runCaptured(adb.path, ["-s", serial, "shell", command], timeout: 30)
            return AndroidLocalRuntimeControlResponse(status: status(), output: result.output, exitCode: result.status)
        case .launchAPK:
            return try launchAPK(request)
        }
    }

    /// Gradle 构建前释放本地虚拟机内存；不会删除运行时镜像。
    public static func pauseForGradleBuildIfRunning(dataFolder: DataFolder) -> Bool {
        let url = dataFolder.androidRuntime.appendingPathComponent("state.json")
        guard let data = try? Data(contentsOf: url),
              var state = try? JSONCoding.decode(PersistedState.self, from: data),
              state.autoPauseDuringBuild,
              let pid = state.pid,
              managedProcess(pid, backend: state.backendKind, runtimeRoot: dataFolder.androidRuntime)
        else { return false }
        _ = Darwin.kill(pid, SIGTERM)
        for _ in 0 ..< 20 where managedProcess(pid, backend: state.backendKind, runtimeRoot: dataFolder.androidRuntime) { usleep(50_000) }
        if managedProcess(pid, backend: state.backendKind, runtimeRoot: dataFolder.androidRuntime) { _ = Darwin.kill(pid, SIGKILL) }
        state.pid = nil
        state.pausedForBuild = true
        if let bytes = try? JSONCoding.encode(state) { try? bytes.write(to: url, options: .atomic) }
        return true
    }

    private func start() throws -> AndroidLocalRuntimeControlResponse {
        try lock.withLock {
            var state = loadStateLocked()
            if let pid = state.pid, isManagedProcess(pid, backend: state.backendKind) {
                state.pausedForBuild = false
                try saveStateLocked(state)
                return AndroidLocalRuntimeControlResponse(status: snapshotLocked(), output: "Android 虚拟机已在运行（PID \(pid)，ADB 127.0.0.1:\(state.adbPort)）")
            }
            state.pid = nil
            let paths = resolvePaths()
            try layout.make(layout.data.androidRuntime)
            let pid: Int32
            let backend: String
            if let executable = paths.kernarium, let rootfs = paths.kernariumRootfs {
                var arguments = ["--vnc-port", "5900", "--adb-port", "\(state.adbPort)", "--rootfs", rootfs.path, "--ram-mb", "1536", "--serial-log", paths.serialLog.path]
                if let kernel = paths.kernel { arguments += ["--kernel", kernel.path] }
                pid = try spawn(executable: executable, arguments: arguments)
                backend = "kernarium"
            } else {
                guard let executable = paths.qemu, let firmware = paths.uefi,
                      let diskA = paths.diskA, let diskB = paths.diskB, let vars = paths.efiVars else {
                    throw ApelinError(.unavailable, "Android 虚拟机引擎或镜像尚未导入")
                }
                try Self.prepareEFIVars(at: vars)
                let qemuRoot = executable
                    .deletingLastPathComponent()
                    .deletingLastPathComponent()
                try Self.prepareQEMUKeymap(at: qemuRoot)
                var arguments = [
                    "-machine", "virt,gic-version=3", "-cpu", "max,pauth-impdef=on",
                    "-accel", Self.qemuTCGAcceleratorArgument, "-m", "1536", "-smp", "4",
                    "-drive", "if=pflash,unit=0,file=\(firmware.path),file.locking=off,format=raw,readonly=on",
                    "-drive", "if=pflash,unit=1,file=\(vars.path),format=raw",
                    "-device", "virtio-blk-pci,drive=vda,bootindex=0", "-drive", "file=\(diskA.path),if=none,id=vda,discard=unmap,detect-zeroes=unmap",
                    "-device", "virtio-blk-pci,drive=vdb,bootindex=1", "-drive", "file=\(diskB.path),if=none,id=vdb,discard=unmap,detect-zeroes=unmap",
                    "-device", Self.qemuVirtioNetworkDeviceArgument, "-netdev", "user,id=net0,hostfwd=tcp:127.0.0.1:\(state.adbPort)-:5555,hostfwd=tcp:127.0.0.1:15554-:5554",
                    "-device", "virtio-gpu-pci,xres=540,yres=1170", "-device", "qemu-xhci,id=usb-bus",
                    "-device", "usb-tablet,bus=usb-bus.0", "-device", "usb-kbd,bus=usb-bus.0", "-device", "virtio-rng-pci",
                    "-vnc", "127.0.0.1:0", "-serial", "file:\(paths.serialLog.path)",
                ]
                if paths.qemuLibrary != nil {
                    arguments += ["-L", qemuRoot.appendingPathComponent("share/qemu", isDirectory: true).path]
                }
                pid = try spawn(executable: executable, arguments: arguments)
                backend = "qemu"
            }
            guard waitForVNCListener(pid: pid, backend: backend) else {
                terminateManagedProcess(pid, backend: backend)
                let tail = runtimeLogTail()
                let detail = tail.isEmpty
                    ? "VNC 端口 127.0.0.1:\(Self.qemuVNCPort) 未能在 \(Int(Self.qemuVNCStartupTimeoutSeconds)) 秒内就绪"
                    : tail
                throw ApelinError(.unavailable, "Android 虚拟机启动失败：\n\(detail)")
            }
            state.pid = pid
            state.backendKind = backend
            state.pausedForBuild = false
            try saveStateLocked(state)
            return AndroidLocalRuntimeControlResponse(status: snapshotLocked(), output: "Android ARM64 虚拟机已启动（PID \(pid)，VNC :5900，ADB :\(state.adbPort)）")
        }
    }

    private func waitForVNCListener(pid: Int32, backend: String) -> Bool {
        let timeoutNanoseconds = UInt64(Self.qemuVNCStartupTimeoutSeconds * 1_000_000_000)
        let deadline = DispatchTime.now().uptimeNanoseconds &+ timeoutNanoseconds
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if Self.isLoopbackPortListening(port: Self.qemuVNCPort), isManagedProcess(pid, backend: backend) {
                return true
            }
            guard Self.processExists(pid) else { return false }
            usleep(100_000)
        }
        return false
    }

    static func isLoopbackPortListening(port: UInt16) -> Bool {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { _ = Darwin.close(descriptor) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7F000001).bigEndian)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    private func terminateManagedProcess(_ pid: Int32, backend: String) {
        guard isManagedProcess(pid, backend: backend) else { return }
        _ = Darwin.kill(pid, SIGTERM)
        for _ in 0 ..< 20 where isManagedProcess(pid, backend: backend) { usleep(50_000) }
        if isManagedProcess(pid, backend: backend) { _ = Darwin.kill(pid, SIGKILL) }
    }

    private func stop(paused: Bool) throws -> AndroidLocalRuntimeControlResponse {
        try lock.withLock {
            var state = loadStateLocked()
            let stopped: Bool
            if let pid = state.pid, isManagedProcess(pid, backend: state.backendKind) {
                _ = Darwin.kill(pid, SIGTERM)
                for _ in 0 ..< 20 where isManagedProcess(pid, backend: state.backendKind) { usleep(50_000) }
                if isManagedProcess(pid, backend: state.backendKind) { _ = Darwin.kill(pid, SIGKILL) }
                stopped = true
            } else { stopped = false }
            if stopped, let adb = try? resolveADB() { _ = runCaptured(adb.path, ["disconnect", "127.0.0.1:\(state.adbPort)"], timeout: 5) }
            state.pid = nil
            state.pausedForBuild = paused
            try saveStateLocked(state)
            let message = paused ? "Android 虚拟机已为构建暂停，磁盘镜像已保留。" : "Android 虚拟机已停止。"
            return AndroidLocalRuntimeControlResponse(status: snapshotLocked(), output: message)
        }
    }

    private func launchAPK(_ request: AndroidLocalRuntimeControlRequest) throws -> AndroidLocalRuntimeControlResponse {
        let url = try resolveAPK(artifactID: request.artifactID, apkPath: request.apkPath, projectName: request.projectName)
        let state = lock.withLock { loadStateLocked() }
        guard let pid = state.pid, isManagedProcess(pid, backend: state.backendKind) else {
            throw ApelinError(.unavailable, "Android 虚拟机未运行，请先启动")
        }
        let serial = "127.0.0.1:\(state.adbPort)"
        let adb = try resolveADB()
        _ = runCaptured(adb.path, ["connect", serial], timeout: 8)
        var booted = false
        for attempt in 0 ..< 6 {
            let check = runCaptured(adb.path, ["-s", serial, "shell", "getprop", "sys.boot_completed"], timeout: 4)
            if check.status == 0, check.output.trimmingCharacters(in: .whitespacesAndNewlines) == "1" { booted = true; break }
            if attempt == 2 { _ = runCaptured(adb.path, ["connect", serial], timeout: 5) }
            sleep(1)
        }
        guard booted else { return AndroidLocalRuntimeControlResponse(status: status(), output: "Android 仍在启动；稍后再尝试安装 APK。") }
        let install = runCaptured(adb.path, ["-s", serial, "install", "-r", url.path], timeout: 90)
        guard install.status == 0 else { return AndroidLocalRuntimeControlResponse(status: status(), output: install.output, exitCode: install.status) }
        let component = request.projectName == nil ? resolveLaunchComponent(apk: url) : resolveLaunchComponent(apk: url)
        guard let component else { return AndroidLocalRuntimeControlResponse(status: status(), output: install.output) }
        let launch = runCaptured(adb.path, ["-s", serial, "shell", "am", "start", "-n", component], timeout: 15)
        return AndroidLocalRuntimeControlResponse(status: status(), output: install.output + "\n" + launch.output, exitCode: launch.status)
    }

    private struct Paths {
        var qemu: URL?; var qemuLibrary: URL?; var uefi: URL?; var diskA: URL?; var diskB: URL?; var efiVars: URL?
        var kernarium: URL?; var kernel: URL?; var kernariumRootfs: URL?; var serialLog: URL
    }

    private func resolvePaths() -> Paths {
        let root = layout.data.androidRuntime
        let qemuRoot = root.appendingPathComponent("qemu", isDirectory: true)
        let vm = root.appendingPathComponent("vm-image", isDirectory: true)
        let kern = root.appendingPathComponent("kernarium", isDirectory: true)
        let kernRootfs = root.appendingPathComponent("kernarium-rootfs", isDirectory: true)
        let qemuPath = qemuRoot.appendingPathComponent("bin/qemu-system-aarch64")
        let kernPath = kern.appendingPathComponent("bin/kernarium-android")
        return Paths(
            qemu: FileManager.default.isExecutableFile(atPath: qemuPath.path) ? qemuPath : nil,
            qemuLibrary: qemuRoot.appendingPathComponent("lib"),
            uefi: existing(qemuRoot.appendingPathComponent("share/qemu/edk2-aarch64-code.fd")),
            diskA: findFile("vda.qcow2", under: vm), diskB: findFile("vdb.qcow2", under: vm), efiVars: findFile("efi_vars.fd", under: vm),
            kernarium: ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 17 && FileManager.default.isExecutableFile(atPath: kernPath.path) ? kernPath : nil,
            kernel: existing(kern.appendingPathComponent("share/kernel", isDirectory: true)),
            kernariumRootfs: hasContents(kernRootfs) ? kernRootfs : nil,
            serialLog: root.appendingPathComponent("serial.log")
        )
    }

    private func snapshotLocked() -> AndroidLocalRuntimeStatus {
        let paths = resolvePaths()
        var state = loadStateLocked()
        if let pid = state.pid, !isManagedProcess(pid, backend: state.backendKind) { state.pid = nil }
        let kernReady = paths.kernarium != nil && paths.kernariumRootfs != nil
        let qemuReady = paths.qemu != nil && paths.uefi != nil
        let imageReady = paths.diskA != nil && paths.diskB != nil
            && paths.efiVars.map(Self.isUsableEFIVars(at:)) == true
        let engine = kernReady || qemuReady
        let rootfs = kernReady || imageReady
        let running = state.pid != nil
        let runtimeState: AndroidLocalRuntimeState = !(engine && rootfs) ? .notInstalled : running ? .running : state.pausedForBuild ? .pausedForBuild : .stopped
        let detail = (kernReady ? "Kernarium UML Linux" : "QEMU ARM64 VM") + " · VNC :5900 · ADB :\(state.adbPort)"
        return AndroidLocalRuntimeStatus(
            state: runtimeState, engineInstalled: engine, rootfsInstalled: rootfs, highVaArtInstalled: rootfs,
            adbSerial: running ? "127.0.0.1:\(state.adbPort)" : nil, adbPort: state.adbPort,
            binderSocketPath: nil, pid: state.pid, binderPID: nil, pausedForBuild: state.pausedForBuild,
            autoPauseDuringBuild: state.autoPauseDuringBuild,
            memoryRSSBytes: state.pid.flatMap { residentMemoryBytes(pid: $0) }, statusDetail: detail
        )
    }

    private var stateURL: URL { layout.data.androidRuntime.appendingPathComponent("state.json") }

    private func loadStateLocked() -> PersistedState {
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return PersistedState() }
        guard let data = try? Data(contentsOf: stateURL), let value = try? JSONCoding.decode(PersistedState.self, from: data) else {
            if UnreadableFile.setAside(stateURL) == nil { stateUnreadable = true }
            return PersistedState()
        }
        return value
    }

    private func saveStateLocked(_ state: PersistedState) throws {
        guard !stateUnreadable else {
            throw ApelinError(.unavailable, "本地运行时状态无法读取且未能安全隔离；为保护原文件，本次更改未保存")
        }
        try layout.make(layout.data.androidRuntime)
        try JSONCoding.encode(state).write(to: stateURL, options: .atomic)
    }

    private func isManagedProcess(_ pid: Int32, backend: String?) -> Bool {
        Self.managedProcess(pid, backend: backend, runtimeRoot: layout.data.androidRuntime)
    }

    private static func managedProcess(_ pid: Int32, backend: String?, runtimeRoot: URL) -> Bool {
        guard pid > 0, processExists(pid), let actual = processPath(pid) else { return false }
        let executable: URL?
        switch backend {
        case "kernarium": executable = runtimeRoot.appendingPathComponent("kernarium/bin/kernarium-android")
        case "qemu": executable = runtimeRoot.appendingPathComponent("qemu/bin/qemu-system-aarch64")
        default: executable = nil
        }
        guard let expected = executable.flatMap({ CanonicalPath.resolve($0.path) }),
              let resolvedActual = CanonicalPath.resolve(actual) else { return false }
        return expected == resolvedActual
    }

    private static func processExists(_ pid: Int32) -> Bool { pid > 0 && Darwin.kill(pid, 0) == 0 }

    private func residentMemoryBytes(pid: Int32) -> Int64? {
        guard pid > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 96)
        let count = buffer.withUnsafeMutableBytes {
            androidRuntimeProcPIDInfo(pid, 4, 0, $0.baseAddress, Int32($0.count))
        }
        guard count == Int32(buffer.count) else { return nil }
        let rss = buffer.withUnsafeBytes { $0.load(fromByteOffset: 8, as: UInt64.self) }
        guard rss <= UInt64(Int64.max) else { return nil }
        return Int64(rss)
    }

    private static func processPath(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let result = buffer.withUnsafeMutableBufferPointer {
            androidRuntimeProcPath(pid, UnsafeMutableRawPointer($0.baseAddress!), UInt32($0.count))
        }
        guard result > 0 else { return nil }
        return String(cString: buffer)
    }

    private func spawn(executable: URL, arguments: [String]) throws -> Int32 {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        let log = layout.data.androidRuntime.appendingPathComponent("runtime.log")
        posix_spawn_file_actions_addopen(&actions, 1, log.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        let prefix = layout.installRoot == "/" ? "" : layout.installRoot
        var environment = ["HOME": layout.home, "PATH": "\(prefix)/usr/bin:\(prefix)/bin:/usr/bin:/bin"]
        if let wx = resolveWXJITDylib() { environment["DYLD_INSERT_LIBRARIES"] = wx.path }
        if let library = resolvePaths().qemuLibrary, FileManager.default.fileExists(atPath: library.path) { environment["DYLD_LIBRARY_PATH"] = library.path }
        let argv = [executable.path] + arguments
        let cArgv: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        let cEnv: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer { cArgv.forEach { free($0) }; cEnv.forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable.path, &actions, nil, cArgv, cEnv)
        guard result == 0 else { throw ApelinError(.unavailable, "无法启动 Android 虚拟机：\(String(cString: strerror(result)))") }
        return pid
    }

    private func resolveWXJITDylib() -> URL? {
        let prefix = layout.installRoot == "/" ? "" : layout.installRoot
        let candidates = [
            URL(fileURLWithPath: "\(prefix)/Applications/Apelin.app/Frameworks/libwx_jit.dylib"),
            URL(fileURLWithPath: "\(prefix)/Applications/Apelin.app/libwx_jit.dylib"),
            layout.data.android.appendingPathComponent("libwx_jit.dylib"),
        ]
        return candidates.first { FileManager.default.isReadableFile(atPath: $0.path) }
    }

    private func resolveAPK(artifactID: String?, apkPath: String?, projectName: String?) throws -> URL {
        if let artifactID, !artifactID.isEmpty {
            let store = ProjectStore(dataFolder: layout.data)
            let record = store.buildsDirectory.appendingPathComponent("artifacts", isDirectory: true).appendingPathComponent("\(artifactID).json")
            if let data = try? Data(contentsOf: record), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let path = json["path"] as? String,
               let resolved = CanonicalPath.resolve(BootstrapRootPath.rebased(path, onto: layout.installRoot)), resolved.hasSuffix(".apk") {
                return URL(fileURLWithPath: resolved)
            }
            throw ApelinError(.notFound, "找不到 APK 产物 \(artifactID)")
        }
        if let raw = apkPath, !raw.isEmpty, !CanonicalPath.containsNUL(raw), let path = CanonicalPath.resolve(raw), path.hasSuffix(".apk") {
            return URL(fileURLWithPath: path)
        }
        if let name = projectName, !name.isEmpty {
            let root = layout.data.projects.appendingPathComponent(name, isDirectory: true)
            for variant in ["debug", "release"] {
                let directory = root.appendingPathComponent("app/build/outputs/apk/\(variant)", isDirectory: true)
                if let file = (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.sorted().first(where: { $0.hasSuffix(".apk") }) {
                    return directory.appendingPathComponent(file)
                }
            }
        }
        throw ApelinError(.badRequest, "请提供 APK 产物 ID、APK 路径或项目名称")
    }

    private func resolveLaunchComponent(apk: URL) -> String? {
        let tools = layout.data.androidSDK.appendingPathComponent("build-tools", isDirectory: true)
        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: tools.path)
        } catch {
            entries = []
        }
        let versions = entries.sorted(by: { AndroidCatalog.compareVersions($0, $1) == .orderedDescending })
        guard let aapt = versions.map({ tools.appendingPathComponent("\($0)/aapt2") }).first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else { return nil }
        let result = runCaptured(aapt.path, ["dump", "badging", apk.path], timeout: 10)
        guard result.status == 0 else { return nil }
        var package: String?, activity: String?
        for line in result.output.split(separator: "\n").map(String.init) {
            if line.hasPrefix("package:") { package = quotedValue(line, marker: "name='") }
            if line.hasPrefix("launchable-activity:") { activity = quotedValue(line, marker: "name='") }
        }
        guard let package, let activity else { return nil }
        return "\(package)/\(activity.hasPrefix(".") ? package + activity : activity)"
    }

    private func quotedValue(_ line: String, marker: String) -> String? {
        guard let start = line.range(of: marker)?.upperBound, let end = line[start...].firstIndex(of: "'") else { return nil }
        return String(line[start ..< end])
    }

    private func resolveADB() throws -> URL {
        let url = layout.data.androidSDK.appendingPathComponent("platform-tools/adb")
        guard FileManager.default.isExecutableFile(atPath: url.path) else { throw ApelinError(.unavailable, "未安装 Android Platform-Tools（adb）") }
        return url
    }

    private func runCaptured(_ executable: String, _ arguments: [String], timeout: Int) -> (status: Int32, output: String) {
        var fds: [Int32] = [0, 0]
        guard Darwin.pipe(&fds) == 0 else { return (-1, "pipe failed") }
        let (readFD, writeFD) = (fds[0], fds[1])
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 1)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 2)
        let prefix = layout.installRoot == "/" ? "" : layout.installRoot
        var environment = ["HOME=\(layout.home)", "ANDROID_USER_HOME=\(layout.data.android.appendingPathComponent(".android").path)", "PATH=\(prefix)/usr/bin:\(prefix)/bin:/usr/bin:/bin"]
        if let wx = resolveWXJITDylib() { environment.append("DYLD_INSERT_LIBRARIES=\(wx.path)") }
        let cArgv = ([executable] + arguments).map { strdup($0) } + [nil]
        let cEnv = environment.map { strdup($0) } + [nil]
        defer { cArgv.forEach { free($0) }; cEnv.forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable, &actions, nil, cArgv, cEnv)
        close(writeFD)
        guard result == 0 else { close(readFD); return (-1, "无法启动命令：\(String(cString: strerror(result)))") }
        _ = fcntl(readFD, F_SETFL, O_NONBLOCK)
        var data = Data(), buffer = [UInt8](repeating: 0, count: 8192), status: Int32 = 0
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        var exited = false
        while Date() < deadline {
            while true {
                let count = Darwin.read(readFD, &buffer, buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            if waitpid(pid, &status, WNOHANG) == pid { exited = true; break }
            usleep(20_000)
        }
        if !exited {
            _ = Darwin.kill(pid, SIGKILL)
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
            data.append(Data("\n[Android] 命令超时\n".utf8))
        } else {
            while true {
                let count = Darwin.read(readFD, &buffer, buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
        }
        close(readFD)
        let code = !exited ? 124 : ((status & 0x7F) == 0 ? ((status >> 8) & 0xFF) : 128 + (status & 0x7F))
        return (code, String(decoding: data, as: UTF8.self))
    }

    private func runtimeLogTail() -> String {
        guard let text = try? String(contentsOf: layout.data.androidRuntime.appendingPathComponent("runtime.log"), encoding: .utf8) else { return "" }
        return text.split(separator: "\n").suffix(15).joined(separator: "\n")
    }

    private func findFile(_ name: String, under directory: URL) -> URL? {
        guard let items = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return nil }
        for case let url as URL in items where url.lastPathComponent == name { return url }
        return nil
    }

    private func hasContents(_ directory: URL) -> Bool {
        !(((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { !$0.hasPrefix(".") }).isEmpty
    }

    private func existing(_ url: URL) -> URL? { FileManager.default.fileExists(atPath: url.path) ? url : nil }
}
