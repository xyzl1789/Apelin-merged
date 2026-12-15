import Darwin
import Foundation
import ApelinCore
import ApelinProtocol
import UIKit

struct PluginAgentTriggerRequest: Sendable, Hashable {
    let id: UUID
    let projectID: String
    let prompt: String

    init(id: UUID = UUID(), projectID: String, prompt: String) {
        self.id = id
        self.projectID = projectID
        self.prompt = prompt
    }
}

final class PluginAgentTriggerInbox: @unchecked Sendable {
    static let shared = PluginAgentTriggerInbox()
    private let lock = NSLock()
    private var pending: [PluginAgentTriggerRequest] = []
    private let capacity = 64

    private init() {}

    @discardableResult
    func submit(_ request: PluginAgentTriggerRequest) -> Bool {
        lock.lock()
        guard pending.count < capacity else { lock.unlock(); return false }
        pending.append(request)
        lock.unlock()
        NotificationCenter.default.post(name: .apelinPluginAgentTrigger, object: request)
        return true
    }

    func take(_ id: UUID) -> PluginAgentTriggerRequest? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return nil }
        return pending.remove(at: index)
    }

    func drain() -> [PluginAgentTriggerRequest] {
        lock.lock()
        defer { lock.unlock() }
        let result = pending
        pending.removeAll()
        return result
    }
}

extension Notification.Name {
    static let apelinPluginAgentTrigger = Notification.Name("com.xyzl.apelin.plugins.agent-trigger")
}

/// 主应用反向执行器。启动轮次与连接对象共同隔离重连，未验证 ACK 的连接不可派发。
final class PluginAppExecutorClient: @unchecked Sendable {
    static let shared = PluginAppExecutorClient()

    private let lock = NSLock()
    private let socketPath: String
    private var connection: PluginExecutorConnection?
    private var runID: UUID?

    init(socketPath: String = PluginPaths.socketPath(home: RoothideRoot.mobileHome(for: Bundle.main.bundlePath), uid: geteuid())) {
        self.socketPath = socketPath
    }

    @objc dynamic func start() {
        lock.lock()
        guard runID == nil else { lock.unlock(); return }
        let run = UUID()
        runID = run
        lock.unlock()
        Thread.detachNewThread { [weak self] in self?.loop(run) }
    }

    @objc dynamic func stop() {
        lock.lock()
        runID = nil
        let old = connection
        connection = nil
        lock.unlock()
        old?.invalidate()
    }

    var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return runID != nil && connection?.isReady == true
    }

    func pushEvent(pluginID: String, subID: String, payload: JSONValue) {
        lock.lock()
        let target = connection
        lock.unlock()
        guard let target, isCurrent(target) else { return }
        let request = PluginRPCRequest(
            method: PluginNativeRPC.event,
            params: .object(["pluginID": .string(pluginID), "id": .string(subID), "payload": payload])
        )
        guard let data = try? JSONEncoder().encode(request) else { return }
        _ = target.enqueueFrame(data)
    }

    private func isRunning(_ run: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return runID == run
    }

    private func isCurrent(_ target: PluginExecutorConnection) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return runID != nil && connection === target && target.isReady
    }

    private func retire(_ target: PluginExecutorConnection, run: UUID) {
        lock.lock()
        if runID == run, connection === target { connection = nil }
        lock.unlock()
        target.invalidate()
    }

    private func loop(_ run: UUID) {
        while isRunning(run) {
            guard let connected = openSocket() else { sleep(2); continue }
            guard let hostPeer = PluginAgentHostPeer.host(on: connected) else {
                close(connected)
                sleep(1)
                continue
            }
            let target = PluginExecutorConnection(fd: connected, peer: hostPeer)
            guard target.prepare(), target.setReceiveTimeout(seconds: 5) else { continue }
            lock.lock()
            guard runID == run else { lock.unlock(); target.invalidate(); return }
            connection = target
            lock.unlock()
            let register = PluginRPCRequest(method: PluginNativeRPC.registerAppExecutor)
            if let data = try? JSONEncoder().encode(register),
               target.writeFrame(data, requiringReady: false),
               let acknowledgement = target.readFrame(),
               let response = try? JSONDecoder().decode(PluginRPCResponse.self, from: acknowledgement),
               response.id == register.id, response.error == nil,
               response.result?.objectValue?["ok"]?.boolValue == true,
               target.setReceiveTimeout(seconds: 0), target.markReady(), isCurrent(target)
            {
                Task { @MainActor [weak self, weak target] in
                    guard let self, let target, self.isCurrent(target) else { return }
                    PluginNativeExecutor.shared.sweepRestores()
                    LurosPluginUISlotManager.shared.refreshFromDisk()
                }
                readLoop(target)
            }
            retire(target, run: run)
            if isRunning(run) { sleep(1) }
        }
    }

    private func openSocket() -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var noSignal: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { close(fd); return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(socketPath.utf8)
        guard utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0 ..< utf8.count { raw[i] = utf8[i] }
            raw[utf8.count] = 0
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { close(fd); return nil }
        return fd
    }

    private func enqueue(on target: PluginExecutorConnection,
                         operation: @escaping @MainActor @Sendable () async -> PluginRPCResponse) {
        let id = UUID()
        let job = PluginExecutorJob()
        guard isCurrent(target), target.addJob(job, id: id) else { target.invalidate(); return }
        let task = Task { @MainActor [weak self] in
            defer { target.finishJob(id) }
            guard let self, !Task.isCancelled, self.isCurrent(target) else { return }
            let response = await operation()
            guard !Task.isCancelled, self.isCurrent(target) else { return }
            self.reply(target, response)
        }
        job.bind(task)
    }

    private func readLoop(_ target: PluginExecutorConnection) {
        while isCurrent(target), let data = target.readFrame() {
            guard isCurrent(target),
                  let json = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let obj = json.objectValue,
                  let method = obj["method"]?.stringValue,
                  let id = obj["id"]?.stringValue
            else { continue }
            let params = obj["params"]?.objectValue ?? [:]
            if method == PluginNativeRPC.exec {
                let pluginID = params["pluginID"]?.stringValue ?? ""
                let op = params["op"]?.stringValue ?? ""
                let inner = params["params"] ?? .object([:])
                enqueue(on: target) {
                    do {
                        let result = try await PluginNativeExecutor.shared.execute(pluginID: pluginID, op: op, params: inner)
                        return PluginRPCResponse(id: id, result: result)
                    } catch {
                        return PluginRPCResponse(id: id, error: error.localizedDescription)
                    }
                }
            } else if method == PluginNativeRPC.requestGrant {
                let pluginID = params["pluginID"]?.stringValue ?? ""
                enqueue(on: target) { [weak self] in
                    let granted = await PluginNativeGrantPrompt.request(pluginID: pluginID, isCurrent: {
                        self?.isCurrent(target) == true
                    })
                    return PluginRPCResponse(id: id, result: .object(["granted": .bool(granted)]))
                }
            } else if method == "agent.trigger" {
                guard let projectID = params["projectID"]?.stringValue,
                      (1 ... 128).contains(projectID.utf8.count),
                      let prompt = params["prompt"]?.stringValue,
                      !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      prompt.utf8.count <= 32 * 1024
                else {
                    reply(target, PluginRPCResponse(id: id, error: "Invalid agent trigger"))
                    continue
                }
                let request = PluginAgentTriggerRequest(projectID: projectID, prompt: prompt)
                enqueue(on: target) { [weak self] in
                    guard !Task.isCancelled, self?.isCurrent(target) == true else {
                        return PluginRPCResponse(id: id, error: "Agent 触发请求的连接已失效")
                    }
                    let accepted = PluginAgentTriggerInbox.shared.submit(request)
                    return accepted
                        ? PluginRPCResponse(id: id, result: .object(["accepted": .bool(true)]))
                        : PluginRPCResponse(id: id, error: "Agent trigger queue is full")
                }
            }
        }
    }

    private func reply(_ target: PluginExecutorConnection, _ response: PluginRPCResponse) {
        guard isCurrent(target), let data = try? response.encodedReply() else { return }
        _ = target.enqueueFrame(data)
    }
}

/// First-use grant prompt for the `native` capability. Lists what the plugin
/// asks for; the answer is persisted and reversible from Settings.
@MainActor
enum PluginNativeGrantPrompt {
    @MainActor
    private final class PendingPrompt {
        var continuation: CheckedContinuation<Bool, Never>?
        var alert: UIAlertController?
        var finished = false

        func finish(_ granted: Bool, dismiss: Bool = false) {
            guard !finished else { return }
            finished = true
            let waiter = continuation
            continuation = nil
            let shown = alert
            alert = nil
            if dismiss { shown?.dismiss(animated: false) }
            waiter?.resume(returning: granted)
        }
    }

    static func request(pluginID: String, isCurrent: @escaping @MainActor @Sendable () -> Bool = { true }) async -> Bool {
        guard !Task.isCancelled, isCurrent() else { return false }
        guard let record = PluginStore.shared.pluginRecord(id: pluginID), record.enabled,
              record.manifest.capabilities?.contains(PluginNativeCapability.native) == true,
              PluginStore.shared.nativeMasterEnabled else { return false }
        let name = record.manifest.localizedName()
        let pending = PendingPrompt()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, !pending.finished, isCurrent(), let presenter = topController() else {
                    continuation.resume(returning: false)
                    return
                }
                pending.continuation = continuation
                let alert = UIAlertController(
                    title: String(localized: "Allow Native Access?"),
                    message: String(localized: "\(name) asks to inspect and modify Luros's interface, run animations and hook methods. You can revoke this any time in Settings ▸ Plugins."),
                    preferredStyle: .alert
                )
                pending.alert = alert
                alert.addAction(UIAlertAction(title: String(localized: "Allow"), style: .default) { _ in
                    guard !pending.finished, isCurrent() else { pending.finish(false); return }
                    guard PluginStore.shared.nativeMasterEnabled,
                          let current = PluginStore.shared.pluginRecord(id: pluginID), current.enabled,
                          current.manifest == record.manifest else { pending.finish(false); return }
                    do {
                        try PluginStore.shared.setNativeGranted(true, pluginID: pluginID)
                        pending.finish(isCurrent() && PluginStore.shared.nativeGranted(pluginID: pluginID))
                    } catch {
                        pending.finish(false)
                    }
                })
                alert.addAction(UIAlertAction(title: String(localized: "Deny"), style: .cancel) { _ in
                    guard !pending.finished, isCurrent() else { pending.finish(false); return }
                    try? PluginStore.shared.setNativeGranted(false, pluginID: pluginID)
                    pending.finish(false)
                })
                presenter.present(alert, animated: true)
            }
        } onCancel: {
            Task { @MainActor in pending.finish(false, dismiss: true) }
        }
    }

    private static func topController() -> UIViewController? {
        var controller = UIApplication.shared.windows.first?.rootViewController
        while let presented = controller?.presentedViewController { controller = presented }
        return controller
    }
}