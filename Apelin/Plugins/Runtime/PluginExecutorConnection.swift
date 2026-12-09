import Darwin
import Dispatch
import Foundation

/// 一个对象只拥有一条连接。失效先 shutdown，最后一个读者／任务释放对象后才 close，
/// 因而旧异步工作不能碰到被系统复用的描述符。所有帧写入共用同一串行锁。
final class PluginExecutorConnection: @unchecked Sendable {
    private let fd: Int32
    private let peer: AppProcessKernelSnapshot
    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private let outgoing = DispatchQueue(label: "com.xyzl.apelin.plugins.executor.write")
    private var invalid = false
    private var ready = false
    private var jobs: [UUID: PluginExecutorJob] = [:]
    private var queuedWrites = 0
    private var queuedBytes = 0

    init(fd: Int32, peer: AppProcessKernelSnapshot) {
        self.fd = fd
        self.peer = peer
    }

    deinit {
        invalidate()
        close(fd)
    }

    var isReady: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !invalid && ready
    }

    private var isUsable: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !invalid
    }

    func prepare() -> Bool {
        var noSignal: Int32 = 1
        var sendTimeout = timeval(tv_sec: 5, tv_usec: 0)
        guard isUsable, peer.stillOwnsPeer(on: fd),
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size)) == 0
        else { invalidate(); return false }
        return true
    }

    func setReceiveTimeout(seconds: Int) -> Bool {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        guard isUsable,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
        else { invalidate(); return false }
        return true
    }

    @discardableResult
    func markReady() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !invalid, peer.stillOwnsPeer(on: fd) else { return false }
        ready = true
        return true
    }

    func readFrame() -> Data? {
        guard isUsable, peer.stillOwnsPeer(on: fd),
              let data = PluginRPCFraming.readFrame(fd: fd),
              isUsable, peer.stillOwnsPeer(on: fd)
        else { invalidate(); return nil }
        return data
    }

    @discardableResult
    func writeFrame(_ payload: Data, requiringReady: Bool = true) -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard isUsable, (!requiringReady || isReady), peer.stillOwnsPeer(on: fd),
              PluginRPCFraming.writeFrame(fd: fd, payload: payload),
              isUsable, peer.stillOwnsPeer(on: fd)
        else { invalidate(); return false }
        return true
    }

    /// UI 不等待读写锁。排队上限同时约束项数和字节，断联后只丢弃、不改投。
    @discardableResult
    func enqueueFrame(_ payload: Data) -> Bool {
        stateLock.lock()
        guard !invalid, ready, !payload.isEmpty, payload.count <= PluginRPCFraming.maximumPayload,
              queuedWrites < 64, queuedBytes <= PluginRPCFraming.maximumPayload - payload.count
        else { stateLock.unlock(); invalidate(); return false }
        queuedWrites += 1
        queuedBytes += payload.count
        stateLock.unlock()
        outgoing.async { [self] in
            _ = writeFrame(payload)
            stateLock.lock()
            queuedWrites -= 1
            queuedBytes -= payload.count
            stateLock.unlock()
        }
        return true
    }

    func addJob(_ job: PluginExecutorJob, id: UUID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !invalid, ready, jobs.count < 64, jobs[id] == nil else { return false }
        jobs[id] = job
        return true
    }

    func finishJob(_ id: UUID) {
        stateLock.lock()
        let job = jobs.removeValue(forKey: id)
        stateLock.unlock()
        job?.finish()
    }

    func invalidate() {
        stateLock.lock()
        guard !invalid else { stateLock.unlock(); return }
        invalid = true
        ready = false
        // 不等待读锁或写锁；唤醒正在阻塞的 I/O，但不提前释放 fd。
        _ = shutdown(fd, SHUT_RDWR)
        let withdrawn = Array(jobs.values)
        jobs.removeAll()
        stateLock.unlock()
        for job in withdrawn { job.cancel() }
    }
}

/// 先登记占位，再绑定 Task：断联或任务快速结束都不能与登记顺序竞争。
final class PluginExecutorJob: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var finished = false

    func bind(_ task: Task<Void, Never>) {
        lock.lock()
        if finished {
            lock.unlock()
            task.cancel()
            return
        }
        self.task = task
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        finished = true
        let old = task
        task = nil
        lock.unlock()
        old?.cancel()
    }

    func finish() {
        lock.lock()
        finished = true
        task = nil
        lock.unlock()
    }
}
