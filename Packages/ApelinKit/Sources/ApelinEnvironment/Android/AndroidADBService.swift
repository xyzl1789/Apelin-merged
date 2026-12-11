import ApelinCore
import ApelinProject
import ApelinProtocol
import Darwin
import Foundation

/// 调用 Android Platform-Tools 的无线 ADB，提供设备枚举、配对、连接、APK 安装和 logcat。
public struct AndroidADBService: Sendable {
    public let layout: EnvironmentLayout
    public init(layout: EnvironmentLayout) { self.layout = layout }

    private func resolveADB() throws -> URL {
        let candidates = [
            layout.data.androidSDK.appendingPathComponent("platform-tools/adb"),
            layout.data.android.appendingPathComponent("bin/adb"),
        ]
        guard let adb = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw ApelinError(.unavailable, "未安装 adb，请先安装 Android Platform-Tools")
        }
        return adb
    }

    public func devices() throws -> AndroidDevicesResponse {
        let result = try runADB(["devices", "-l"])
        guard result.status == 0 else { throw ApelinError(.unavailable, "adb devices 失败：\(result.output)") }
        var values: [AndroidDevice] = []
        for raw in result.output.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") { continue }
            let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard parts.count >= 2 else { continue }
            var model: String?, product: String?, transportID: String?
            for token in parts.dropFirst(2) {
                if token.hasPrefix("model:") { model = String(token.dropFirst(6)) }
                if token.hasPrefix("product:") { product = String(token.dropFirst(8)) }
                if token.hasPrefix("transport_id:") { transportID = String(token.dropFirst(13)) }
            }
            values.append(AndroidDevice(serial: parts[0], state: parts[1], model: model, product: product, transportID: transportID))
        }
        return AndroidDevicesResponse(devices: values)
    }

    public func pair(_ request: AndroidPairRequest) throws -> AndroidADBCommandResponse {
        let address = request.address.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = request.pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !code.isEmpty else { throw ApelinError(.badRequest, "地址和配对码不能为空") }
        let result = try runADB(["pair", address, code])
        let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return AndroidADBCommandResponse(succeeded: result.status == 0 && !output.lowercased().contains("failed"), output: output)
    }

    public func connect(_ request: AndroidConnectRequest) throws -> AndroidADBCommandResponse {
        let address = request.address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { throw ApelinError(.badRequest, "地址不能为空") }
        let result = try runADB(["connect", address])
        let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = output.lowercased()
        return AndroidADBCommandResponse(succeeded: result.status == 0 && (lower.contains("connected to") || lower.contains("already connected")), output: output)
    }

    public func installAPK(_ request: AndroidInstallAPKRequest) throws -> AndroidInstallAPKResponse {
        let serial = try resolveTargetSerial(requested: request.serial)
        let path = try resolveAPKPath(artifactID: request.artifactID, apkPath: request.apkPath)
        let install = try runADB(["-s", serial, "install", "-r", path])
        guard install.status == 0 else { throw ApelinError(.internal, "adb 安装失败：\(install.output)") }
        var output = install.output.trimmingCharacters(in: .whitespacesAndNewlines)
        var launched = false
        if let component = request.launchComponent?.trimmingCharacters(in: .whitespacesAndNewlines), !component.isEmpty {
            let launch = try runADB(["-s", serial, "shell", "am", "start", "-n", component])
            launched = launch.status == 0
            output += "\n" + launch.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return AndroidInstallAPKResponse(serial: serial, output: output, launched: launched)
    }

    public func logcat(_ request: AndroidLogcatRequest) throws -> AndroidLogcatResponse {
        let serial = try resolveTargetSerial(requested: request.serial)
        let lines = max(1, min(request.lines, 2000))
        if request.clearBeforeRead { _ = try? runADB(["-s", serial, "logcat", "-c"]) }
        var args = ["-s", serial, "logcat", "-d", "-t", "\(lines)"]
        if let filter = request.filterSpec?.trimmingCharacters(in: .whitespacesAndNewlines), !filter.isEmpty { args.append(filter) }
        let result = try runADB(args)
        guard result.status == 0 else { throw ApelinError(.internal, "adb logcat 失败：\(result.output)") }
        return AndroidLogcatResponse(serial: serial, text: result.output)
    }

    private func resolveTargetSerial(requested: String?) throws -> String {
        if let requested = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !requested.isEmpty { return requested }
        guard let device = try devices().devices.first(where: { $0.state == "device" }) else {
            throw ApelinError(.unavailable, "没有在线 Android 设备，请先执行 connect")
        }
        return device.serial
    }

    private func resolveAPKPath(artifactID: String?, apkPath: String?) throws -> String {
        if let artifactID, !artifactID.isEmpty {
            let store = ProjectStore(dataFolder: layout.data)
            let url = store.buildsDirectory.appendingPathComponent("artifacts", isDirectory: true).appendingPathComponent("\(artifactID).json")
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let raw = object["path"] as? String else {
                throw ApelinError(.notFound, "找不到产物 \(artifactID)")
            }
            let rebased = BootstrapRootPath.rebased(raw, onto: layout.installRoot)
            guard let resolved = CanonicalPath.resolve(rebased), resolved.hasSuffix(".apk"), FileManager.default.fileExists(atPath: resolved) else {
                throw ApelinError(.notFound, "APK 产物文件已不存在")
            }
            return resolved
        }
        if let apkPath, !apkPath.isEmpty, !CanonicalPath.containsNUL(apkPath), let resolved = CanonicalPath.resolve(apkPath), resolved.hasSuffix(".apk"), FileManager.default.fileExists(atPath: resolved) {
            return resolved
        }
        throw ApelinError(.badRequest, "请提供 artifactID 或 apkPath")
    }

    private func runADB(_ arguments: [String]) throws -> (status: Int32, output: String) {
        let adb = try resolveADB()
        var fds: [Int32] = [0, 0]
        guard Darwin.pipe(&fds) == 0 else { throw POSIXError(.EMFILE) }
        let (readEnd, writeEnd) = (fds[0], fds[1])
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 2)
        let prefix = layout.installRoot == "/" ? "" : layout.installRoot
        let env = [
            "HOME=\(layout.data.android.path)",
            "ANDROID_USER_HOME=\(layout.data.android.appendingPathComponent(".android").path)",
            "PATH=\(prefix)/usr/bin:\(prefix)/bin:/usr/bin:/bin",
        ]
        let argv = [adb.path] + arguments
        let cArgv = argv.map { strdup($0) } + [nil]
        let cEnv = env.map { strdup($0) } + [nil]
        defer { cArgv.forEach { free($0) }; cEnv.forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, adb.path, &actions, nil, cArgv, cEnv)
        close(writeEnd)
        guard result == 0 else { close(readEnd); throw ApelinError(.unavailable, "无法启动 adb") }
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
