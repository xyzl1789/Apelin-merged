import ApelinCore
import ApelinProtocol
import Foundation

// 仅替换宿主依赖以执行生产Handler的解码前门禁；不构造真实宿主、文件、网络或审批。
// serve只记录“进入解码”而不执行闭包，授权来源本身仍由生产Proxy的内核取证与静态契约覆盖。
enum Caller: Equatable, Sendable { case app; case worker(WorkerRole, instance: String?) }
typealias HostReply = Bool
struct HostRequest: Sendable {
    let operation: AppOperation
    let caller: Caller
    var applicationPeer: ChannelApplicationPeer?
    var descriptors: [Int] = []
    func fail(_ error: any Error) -> HostReply { _ = error; return true }
    func serve<R: OperationRequest>(_ type: R.Type, _ body: (R) async throws -> R.Response) async -> HostReply {
        _ = type; _ = body; return false
    }
}
actor GateRegistry {
    struct Record: Sendable { var state: TaskState }
    func bindPetHUDPluginRelay(_ relay: AgentPluginRelay) { _ = relay }
    func lastEvent(_ id: TaskID, kind: String, field: String, equals: String) -> TaskEvent? { nil }
    func record(_ id: TaskID) -> Record? { nil }
}
final class SessionHost: @unchecked Sendable {
    let pluginRelay = AgentPluginRelay()
    let registry = GateRegistry()
}
enum AgentSessionTable {
    struct Project: Sendable { var id: String }
    struct Entry: Sendable { var sessionID: String; var project: Project; var task: TaskHandle }
    actor Table {
        func entry(_ id: String) -> Entry? { nil }
        func consume(_ id: String, approvalID: String) -> Bool { false }
    }
    static let shared = Table()
}

@main
private enum PluginBubbleHandlerCheck {
    static func main() async {
        let host = SessionHost()
        let source = ChannelApplicationPeer(pid: 501, startedAtSeconds: 100, startedAtMicroseconds: 10)
        var count = 0
        for operation in [AppOperation.agentPluginSync, .agentPluginReply] {
            let missing = HostRequest(operation: operation, caller: .app, applicationPeer: nil)
            let deniedMissing = await AgentPluginHandler.handle(missing, host: host)
            precondition(deniedMissing, "内部.app没有代理来源时必须在解码前拒绝")
            let worker = HostRequest(operation: operation, caller: .worker(.agent, instance: UUID().uuidString), applicationPeer: source)
            let deniedWorker = await AgentPluginHandler.handle(worker, host: host)
            precondition(deniedWorker, "worker即使伪造字段也不能成为主应用")
            let descriptors = HostRequest(operation: operation, caller: .app, applicationPeer: source, descriptors: [1])
            let deniedDescriptors = await AgentPluginHandler.handle(descriptors, host: host)
            precondition(deniedDescriptors, "带描述符请求拒绝")
            let trusted = HostRequest(operation: operation, caller: .app, applicationPeer: source)
            let enteredDecode = await AgentPluginHandler.handle(trusted, host: host)
            precondition(!enteredDecode, "有内部来源的正常.app才进入serve；本测试不运行闭包")
            count += 4
        }
        print("生产插件Handler解码前门禁回归通过：\(count)项合成宿主断言。")
    }
}
