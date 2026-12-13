import ApelinCore
import ApelinProtocol
import CAppProcessIdentity
import CApelinPetControl
import Darwin
import Foundation

/// 只连接现存的 mobile 宿主。点击与目录使用不同队列，慢插件不能阻止窗口续租和审批。
struct PetPluginClient: Sendable {
    let directory: String
    let executable: String
    let daemon: String
    private let catalogIO = DispatchQueue(label: "com.xyzl.apelin.pet.catalog")
    private let actionIO = DispatchQueue(label: "com.xyzl.apelin.pet.invoke")

    init(home: String, executable: String, daemon: String) {
        directory = PluginPaths.socketDirectory(home: home, uid: WorkerRole.mobileUID)
        self.executable = executable
        self.daemon = daemon
    }

    func exchange(_ request: PetPluginRequest) async -> PetPluginReply? {
        let io = request.operation == .catalog ? catalogIO : actionIO
        return await withCheckedContinuation { continuation in
            io.async { continuation.resume(returning: transact(request)) }
        }
    }

    private func transact(_ request: PetPluginRequest) -> PetPluginReply? {
        guard APDaemonProcessIsSessionHost(daemon),
              (try? request.validate(now: ProcessInfo.processInfo.systemUptime)) != nil,
              let body = try? JSONCoding.encode(request) else { return nil }
        let fd = APPetPluginConnect(directory)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard let peer = AppProcessKernelSnapshot.peer(on: fd), peer.isMobile, peer.identity.role == .pluginHost,
              peer.isTrustedApplicationExecutable(executable), peer.stillOwnsPeer(on: fd) else { return nil }
        let remaining = request.expiresUptime - ProcessInfo.processInfo.systemUptime
        guard remaining >= 0.001, remaining <= 6 else { return nil }
        var bytes = Data(count: Int(AP_PET_PLUGIN_MAX_BYTES))
        var length = 0
        let ok = peer.withNativeSnapshot { host in
            body.withUnsafeBytes { input in
                bytes.withUnsafeMutableBytes { output in
                    APPetPluginExchange(fd, host, input.baseAddress, input.count, output.baseAddress, output.count,
                                        &length, UInt32(remaining * 1000))
                }
            }
        }
        // 传输层在半关闭之前已复核同一个内核实例，失败不可改投主应用重放。
        guard ok, let reply = try? JSONCoding.decode(PetPluginReply.self, from: Data(bytes.prefix(length))),
              (try? reply.validate(for: request, now: ProcessInfo.processInfo.systemUptime)) != nil else { return nil }
        return reply
    }
}
