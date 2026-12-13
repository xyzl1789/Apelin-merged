import Darwin
import Foundation
import ApelinCore
import ApelinProtocol

/// 宿主反向通道：握手与读循环始终绑定同一个连接对象，旧连接不移交请求或事件。
final class PluginNativeBridge: @unchecked Sendable {
    private struct PendingReply {
        let connection: PluginExecutorConnection
        let continuation: CheckedContinuation<JSONValue, Error>
    }

    private let lock = NSLock()
    private var connection: PluginExecutorConnection?
    private var attachmentID: UUID?
    private var pending: [String: PendingReply] = [:]

    var onEvent: ((String, String, JSONValue, PluginExecutorConnection) -> Void)?
    var onAttach: (@Sendable (PluginExecutorConnection, AppProcessKernelSnapshot) -> Void)?

    @objc dynamic var isAttached: Bool {
        lock.lock()
        defer { lock.unlock() }
        return connection?.isReady == true
    }

    /// 调用后无论成功与否都由本方法接管 fd；ACK 发完前不能对外发布 ready。
    @discardableResult
    func attach(fd: Int32, peer: AppProcessKernelSnapshot, acknowledgement: Data) -> Bool {
        let next = PluginExecutorConnection(fd: fd, peer: peer)
        let ticket = UUID()
        lock.lock()
        attachmentID = ticket
        lock.unlock()
        guard next.prepare(), next.writeFrame(acknowledgement, requiringReady: false) else { return false }
        lock.lock()
        guard attachmentID == ticket, next.markReady() else {
            lock.unlock()
            next.invalidate()
            return false
        }
        attachmentID = nil
        let old = connection
        old?.invalidate()
        connection = next
        let retired = old.map { takePendingLocked(on: $0) } ?? []
        lock.unlock()
        for reply in retired {
            reply.continuation.resume(throwing: ApelinError(.unavailable, "App executor disconnected"))
        }
        Thread.detachNewThread { [weak self] in self?.readLoop(next) }
        // readLoop 若先发现断线，flush 自己仍会检查 isAttached，不会把旧请求改投新 fd。
        onAttach?(next, peer)
        return true
    }

    @objc dynamic func detach() {
        lock.lock()
        let old = connection
        connection = nil
        attachmentID = nil
        let retired = Array(pending.values)
        pending.removeAll()
        lock.unlock()
        old?.invalidate()
        for reply in retired {
            reply.continuation.resume(throwing: ApelinError(.unavailable, "App executor disconnected"))
        }
    }

    private func detach(_ expected: PluginExecutorConnection) {
        lock.lock()
        if connection === expected { connection = nil }
        let retired = takePendingLocked(on: expected)
        lock.unlock()
        expected.invalidate()
        for reply in retired {
            reply.continuation.resume(throwing: ApelinError(.unavailable, "App executor disconnected"))
        }
    }

    private func takePendingLocked(on expected: PluginExecutorConnection) -> [PendingReply] {
        let ids = pending.compactMap { $0.value.connection === expected ? $0.key : nil }
        return ids.compactMap { pending.removeValue(forKey: $0) }
    }

    private func complete(_ id: String, on expected: PluginExecutorConnection, result: Result<JSONValue, Error>) {
        lock.lock()
        guard let reply = pending[id], reply.connection === expected else { lock.unlock(); return }
        pending[id] = nil
        let current = connection === expected && expected.isReady
        lock.unlock()
        reply.continuation.resume(with: current ? result : .failure(ApelinError(.unavailable, "App executor disconnected")))
    }

    /// 取消或超时后的执行结果未知；关闭原通道以撤回原执行器任务，绝不重投。
    private func withdraw(_ id: String, error: Error) {
        lock.lock()
        guard let reply = pending.removeValue(forKey: id) else { lock.unlock(); return }
        let target = reply.connection
        if connection === target { connection = nil }
        let retired = takePendingLocked(on: target)
        lock.unlock()
        target.invalidate()
        reply.continuation.resume(throwing: error)
        for other in retired {
            other.continuation.resume(throwing: ApelinError(.unavailable, "App executor disconnected"))
        }
    }

    func call(method: String, params: JSONValue, timeout: TimeInterval = 10) async throws -> JSONValue {
        guard timeout.isFinite, timeout > 0, timeout <= 120 else { throw AgentPluginWire.invalid }
        let id = UUID().uuidString.lowercased()
        let data = try JSONEncoder().encode(PluginRPCRequest(id: id, method: method, params: params))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !Task.isCancelled, let target = connection, target.isReady, pending.count < 64 else {
                    lock.unlock()
                    continuation.resume(throwing: ApelinError(.unavailable, "No app executor connected"))
                    return
                }
                pending[id] = PendingReply(connection: target, continuation: continuation)
                lock.unlock()
                guard target.enqueueFrame(data) else {
                    detach(target)
                    return
                }
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    self?.withdraw(id, error: ApelinError(.unavailable, "Native op timed out"))
                }
            }
        } onCancel: { [weak self] in
            self?.withdraw(id, error: CancellationError())
        }
    }

    private func isCurrent(_ expected: PluginExecutorConnection) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return connection === expected && expected.isReady
    }

    private func readLoop(_ target: PluginExecutorConnection) {
        defer { detach(target) }
        while isCurrent(target), let data = target.readFrame() {
            guard isCurrent(target),
                  let json = try? JSONDecoder().decode(JSONValue.self, from: data),
                  let obj = json.objectValue
            else { continue }
            if let method = obj["method"]?.stringValue {
                guard method == PluginNativeRPC.event else { continue }
                let params = obj["params"]?.objectValue ?? [:]
                let pluginID = params["pluginID"]?.stringValue ?? ""
                let subID = params["id"]?.stringValue ?? ""
                let payload = params["payload"] ?? .null
                onEvent?(pluginID, subID, payload, target)
                if let id = obj["id"]?.stringValue,
                   let ack = try? JSONEncoder().encode(PluginRPCResponse(id: id, result: .object(["ok": .bool(true)])))
                {
                    guard target.writeFrame(ack) else { return }
                }
            } else {
                guard let response = try? JSONDecoder().decode(PluginRPCResponse.self, from: data) else { continue }
                let result: Result<JSONValue, Error>
                if let error = response.error { result = .failure(ApelinError(.internal, error)) }
                else { result = .success(response.result ?? .null) }
                complete(response.id, on: target, result: result)
            }
        }
    }
}
