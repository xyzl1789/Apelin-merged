import ApelinProtocol
import Foundation

/// 主应用只是领取者：不从日志恢复派发，不调用批准／作答／停止会话，不创建插件宿主。
actor PluginAgentBridge {
    static let shared = PluginAgentBridge()
    private let epoch = UUID()
    private var sequence: UInt64 = 0
    private var loop: Task<Void, Never>?
    private var announced = false
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private init() {}

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                do { try await Task.sleep(for: .milliseconds(300)) } catch { break }
            }
        }
    }
    private func poll() async {
        let instances = await PluginSupervisor.shared.runningInstances()
        // 启动时没有手动运行实例就不连接宿主；撤下旧目录只发一次空快照。
        guard !instances.isEmpty || announced || !jobs.isEmpty, sequence < UInt64.max else { return }
        sequence += 1
        do {
            let response = try await ApelinService.app.agentPluginSync(.init(epoch: epoch, sequence: sequence, instances: instances))
            announced = !instances.isEmpty
            for claim in response.claims {
                guard jobs.count < 16, jobs[claim.claimID] == nil else { continue }
                jobs[claim.claimID] = Task { [weak self] in
                    guard let self else { return }; await self.execute(claim)
                }
            }
        } catch {
            // 撤目录失败由宿主三秒租约使其失效，不为一份空目录长期唤醒 daemon。
            if instances.isEmpty, jobs.isEmpty { announced = false }
        }
    }
    private func execute(_ claim: AgentPluginClaim) async {
        defer { jobs.removeValue(forKey: claim.claimID) }
        let response: AgentPluginReplyRequest
        do {
            let result = try await PluginSupervisor.shared.dispatch(claim.invocation, expiresUptime: claim.expiresUptime)
            response = .init(epoch: epoch, claim: claim, resultJSON: result, failure: nil)
        } catch {
            // 失败正文有固定上限，不把底层路径／环境回送插件或模型。
            response = .init(epoch: epoch, claim: claim, resultJSON: nil, failure: "插件执行失败、已撤销或隔离证据不可用；不会自动重试。")
        }
        do { _ = try await ApelinService.app.agentPluginReply(response) }
        catch { /* 一次性回传失败保持未知，不重执行，也不重投递。 */ }
    }
}
