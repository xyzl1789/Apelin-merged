import CAppProcessIdentity
import CAppXPC
import Darwin
import Dispatch
import Foundation
import ApelinCore
import ApelinProtocol

/// Supervises the standalone mobile JS plugin host process (`Luros --plugin-host`)
/// from `lurosd-session`.
///
/// Runs as `mobile` in its own session (`POSIX_SPAWN_SETSID`) so background plugin
/// services survive app suspension and plugin crashes never affect `lurosd` or the UI.
/// Does not count toward `WorkReport.activeTasks`, preserving `lurosd` idle exit.
final class PluginHostSupervisor: @unchecked Sendable {
    private let installRoot: String
    private let home: String
    private let stateURL: URL
    private let lockPath: String
    private let socketPath: String
    private let queue = DispatchQueue(label: "com.fluoxetine.lurosd.plugin-host-supervisor")

    private var controlToken: Int32 = 0
    private var observingControl = false
    private var stopped = false
    private var currentPID: pid_t?
    private var currentStart: (seconds: UInt64, microseconds: UInt32)?
    private var lastSpawnAttempt: Date = .distantPast
    private var recentRespawnDates: [Date] = []

    init(installRoot: String, home: String, dataRoot: URL) {
        self.installRoot = installRoot
        self.home = home
        let pluginsDir = dataRoot.appendingPathComponent(PluginPaths.directoryName, isDirectory: true)
        self.stateURL = pluginsDir.appendingPathComponent(PluginPaths.stateFileName)
        let uid = UInt32(WorkerRole.mobileUID)
        self.lockPath = PluginPaths.lockPath(home: home, uid: uid)
        self.socketPath = PluginPaths.socketPath(home: home, uid: uid)
    }

    func start() {
        queue.async { [self] in
            guard !stopped else { return }
            registerObservers()
            reconcileOnQueue(forceStart: false, reason: "startup")
        }
    }

    func stopObserving() {
        queue.sync {
            stopped = true
            if observingControl {
                notify_cancel(controlToken)
                observingControl = false
            }
        }
    }

    func status() -> PluginHostStatusResponse {
        queue.sync {
            let running = isHostRunning() && hostIsCurrent()
            if !running {
                currentPID = nil
                currentStart = nil
            }
            return PluginHostStatusResponse(
                running: running,
                pid: running ? currentPID : nil,
                socketPath: socketPath
            )
        }
    }

    func ensure(forceStart: Bool) -> PluginHostStatusResponse {
        queue.sync {
            reconcileOnQueue(forceStart: forceStart, reason: forceStart ? "ensure-force" : "ensure")
            let running = isHostRunning() && hostIsCurrent()
            if !running {
                currentPID = nil
                currentStart = nil
            }
            return PluginHostStatusResponse(
                running: running,
                pid: running ? currentPID : nil,
                socketPath: socketPath
            )
        }
    }

    func restart() -> PluginHostStatusResponse {
        queue.sync {
            terminateExistingOnQueue()
            lastSpawnAttempt = .distantPast
            reconcileOnQueue(forceStart: true, reason: "restart")
            let running = isHostRunning() && hostIsCurrent()
            return PluginHostStatusResponse(
                running: running,
                pid: running ? currentPID : nil,
                socketPath: socketPath
            )
        }
    }

    private func registerObservers() {
        guard !observingControl else { return }
        var token: Int32 = 0
        if notify_register_dispatch(
            PluginPaths.controlNotification,
            &token,
            queue
        ) { [weak self] _ in
            self?.reconcileOnQueue(forceStart: false, reason: "control")
        } == NOTIFY_STATUS_OK {
            controlToken = token
            observingControl = true
        }
    }

    private func hasEnabledPlugins() -> Bool {
        // persisted-read: read-only check whether any plugin is enabled; never written back.
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(PluginRegistryState.self, from: data)
        else {
            return false
        }
        return state.hasEnabledPlugins
    }

    private func isHostRunning() -> Bool {
        let fd = open(lockPath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            return false
        }
        return errno == EWOULDBLOCK || errno == EAGAIN
    }

    /// 单实例锁可能被升级前的旧宿主占着；确认锁背后是本安装当前可执行的 mobile 插件宿主。
    private func hostIsCurrent() -> Bool {
        if let pid = currentPID, let expected = currentStart,
           let current = ProcessCredentials(pid: pid),
           current.startedAtSeconds == expected.seconds,
           current.startedAtMicroseconds == expected.microseconds,
           let executable = resolveExecutable(),
           APProcessIsRunningPluginHost(pid, executable) {
            return true
        }
        guard let executable = resolveExecutable() else { return false }
        for pid in allProcessIDs() where pid > 1 {
            if APProcessIsRunningPluginHost(pid, executable) { return true }
        }
        return false
    }

    private func terminateExistingOnQueue() {
        if let pid = currentPID, pid > 0, let expected = currentStart,
           let current = ProcessCredentials(pid: pid),
           current.startedAtSeconds == expected.seconds,
           current.startedAtMicroseconds == expected.microseconds {
            kill(pid, SIGTERM)
            usleep(250_000)
            if let after = ProcessCredentials(pid: pid),
               after.startedAtSeconds == expected.seconds,
               after.startedAtMicroseconds == expected.microseconds {
                kill(pid, SIGKILL)
                usleep(100_000)
            }
        }
        currentPID = nil
        currentStart = nil
        cleanupStaleHostOnQueue()
    }

    /// 旧版本可能在升级后仍占着单实例锁，导致监督器误以为宿主正常运行。
    /// 只清理本安装同一可执行文件、同一 mobile 用户且 `--plugin-host` 的遗留实例。
    private func cleanupStaleHostOnQueue() {
        guard let executable = resolveExecutable() else { return }
        for pid in allProcessIDs() where pid != currentPID {
            guard let credentials = ProcessCredentials(pid: pid), credentials.matches(.mobile),
                  credentials.startedAtSeconds > 0,
                  APProcessIsPluginHost(pid, executable) else { continue }
            NSLog("lurosd-session: terminating stale plugin-host pid=%d", pid)
            kill(pid, SIGTERM)
            usleep(250_000)
            if let current = ProcessCredentials(pid: pid),
               current.startedAtSeconds == credentials.startedAtSeconds,
               current.startedAtMicroseconds == credentials.startedAtMicroseconds {
                kill(pid, SIGKILL)
                usleep(100_000)
            }
        }
    }

    private func resolveExecutable() -> String? {
        let base = installRoot == "/" ? "/Applications/Apelin.app/Apelin" : installRoot + "/Applications/Apelin.app/Apelin"
        guard let canonical = canonicalPath(base), isRootOwnedExecutable(canonical) else {
            return nil
        }
        return canonical
    }

    private func reconcileOnQueue(forceStart: Bool, reason: String) {
        guard !stopped else { return }
        if isHostRunning(), hostIsCurrent() { return }
        // 锁存在但背后不是当前可执行的宿主（常见于升级后遗留的旧宿主）：清理本安装的旧插件宿主。
        currentPID = nil
        currentStart = nil
        if isHostRunning() {
            cleanupStaleHostOnQueue()
        }
        if isHostRunning(), hostIsCurrent() { return }
        if isHostRunning() { return }
        if !forceStart && !hasEnabledPlugins() { return }

        let now = Date()
        if !forceStart && reason != "control" && now.timeIntervalSince(lastSpawnAttempt) < 1.2 {
            return
        }
        lastSpawnAttempt = now

        guard let executable = resolveExecutable() else {
            NSLog("lurosd-session: plugin-host executable not trusted or missing")
            return
        }

        do {
            let pid = try spawnHostProcess(executable: executable)
            currentPID = pid
            currentStart = ProcessCredentials(pid: pid).map { ($0.startedAtSeconds, $0.startedAtMicroseconds) }
            NSLog("lurosd-session: spawned plugin-host pid=%d reason=%@", pid, reason)
            reapWhenExited(pid, queue: queue) { [weak self] status in
                self?.handleChildExit(pid: pid, waitStatus: status)
            }
            // Wait briefly for lock/socket readiness so callers can connect immediately.
            for _ in 0 ..< 25 {
                if isHostRunning() && access(socketPath, F_OK) == 0 {
                    break
                }
                usleep(40_000)
            }
        } catch {
            NSLog("lurosd-session: failed to spawn plugin-host (%@)", String(describing: error))
        }
    }

    private func handleChildExit(pid: pid_t, waitStatus: Int32) {
        guard !stopped else { return }
        if currentPID == pid {
            currentPID = nil
            currentStart = nil
        }
        let exitedNormally = (waitStatus & 0x7f) == 0
        let exitCode = (waitStatus >> 8) & 0xff
        if exitedNormally && exitCode == 0 {
            recentRespawnDates.removeAll()
            return
        }

        NSLog("lurosd-session: plugin-host pid=%d exited abnormally (status=%d)", pid, waitStatus)
        guard hasEnabledPlugins() else { return }

        let now = Date()
        recentRespawnDates = recentRespawnDates.filter { now.timeIntervalSince($0) < 30.0 }
        guard recentRespawnDates.count < 4 else {
            NSLog("lurosd-session: plugin-host respawn throttled after 4 rapid exits")
            return
        }
        recentRespawnDates.append(now)

        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.reconcileOnQueue(forceStart: false, reason: "crash-recovery")
        }
    }

    private func spawnHostProcess(executable: String) throws -> pid_t {
        guard let temporary = ApelinControlDirectory.ensureTemporaryDirectory(home: home) else {
            throw ApelinError(.unavailable, "插件宿主临时目录不可用")
        }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }

        for fd: Int32 in 0 ... 2 {
            posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0)
        }

        var everySignal = sigset_t()
        var noSignal = sigset_t()
        sigfillset(&everySignal)
        sigemptyset(&noSignal)
        posix_spawnattr_setsigdefault(&attributes, &everySignal)
        posix_spawnattr_setsigmask(&attributes, &noSignal)

        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
            | app_posix_spawn_setsid_flag()
        posix_spawnattr_setflags(&attributes, flags)

        let identity = SpawnIdentity.mobile
        var groups = [identity.gid]
        if spawnSetGroups(&attributes, 1, &groups, identity.uid) != 0 { throw SpawnError.failed }
        if spawnSetGID(&attributes, identity.gid) != 0 { throw SpawnError.failed }
        if spawnSetUID(&attributes, identity.uid) != 0 { throw SpawnError.failed }

        let prefix = installRoot == "/" ? "" : installRoot
        let args = [executable, "--plugin-host"]
        let env = [
            "HOME=\(home)",
            "TMPDIR=" + temporary,
            "APELIN_PREFIX=\(prefix)",
            "PATH=\(prefix)/usr/bin:\(prefix)/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        ]

        var pid: pid_t = 0
        let status = Self.withCStrings(args) { argv in
            Self.withCStrings(env) { envp in
                posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
            }
        }
        guard status == 0 else {
            NSLog("lurosd-session: posix_spawn plugin-host failed: %d (%s)", status, strerror(status))
            throw SpawnError.failed
        }

        do {
            try verifyDropped(pid, to: identity)
        } catch {
            var ignored: Int32 = 0
            waitpid(pid, &ignored, 0)
            throw error
        }
        return pid
    }

    private static func withCStrings<T>(
        _ strings: [String],
        _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> T
    ) -> T {
        var pointers = strings.map { strdup($0) }
        pointers.append(nil)
        defer { pointers.forEach { free($0) } }
        return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
    }
}
