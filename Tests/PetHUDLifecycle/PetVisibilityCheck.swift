import ApelinProtocol
import Foundation

// 单独的测试进程，在内存里模拟设置变化，不读取设备偏好或连接实际后台。
private enum TestPreferences {
    @TaskLocal static var showInApp: Bool = CommandLine.arguments.contains("--show-in-app")
}
func LPLoadEnabled() -> Bool { !CommandLine.arguments.contains("--disabled") }
func LPLoadInteractive() -> Bool { true }
func LPLoadLifecycle() -> Int { PetHUDLifecycleMode.manualOnly.rawValue }
func LPLoadShowInApp() -> Bool { TestPreferences.showInApp }

extension ApelinService {
    static let app = PetVisibilityService()
}

actor PetVisibilityService {
    private(set) var requests: [PetHUDConfigureRequest] = []
    private(set) var rejectedEpochs = 0
    private var epoch = "first"
    private var unavailableReads = 0
    private(set) var statusReads = 0
    enum Failure: Error { case oldEpoch, unavailable }
    enum Interleaving {
        case sameStateThenFailure
        case staleFailure
        case wrongEpoch
        case pollDuringSubmit
        case manualThenRestart
        case toggleDuringRestart
    }
    private var nextInterleaving: Interleaving?

    func interleave(_ scenario: Interleaving) {
        precondition(nextInterleaving == nil)
        nextInterleaving = scenario
    }

    func restart() { epoch = "second" }
    func interrupt(epoch: String = "third", failedReads: Int = 1) {
        self.epoch = epoch
        unavailableReads = failedReads
    }
    func petHUDStatus() async throws -> PetHUDStatus {
        statusReads += 1
        if unavailableReads > 0 {
            unavailableReads -= 1
            throw Failure.unavailable
        }
        return PetHUDStatus(epoch: epoch)
    }

    func petHUDConfigure(_ request: PetHUDConfigureRequest) async throws -> PetHUDStatus {
        guard request.expectedEpoch == epoch else {
            rejectedEpochs += 1
            throw Failure.oldEpoch
        }
        let scenario = nextInterleaving
        nextInterleaving = nil
        if case .manualThenRestart = scenario {
            precondition(request.manualActivation == true, "本次只允许显式手动开启一次")
        } else {
            precondition(request.manualActivation == nil, "显示状态不能重放手动点击")
        }
        requests.append(request)
        let client = PetHUDSupervisor.shared
        if request.intentSequence == 1 {
            if CommandLine.arguments.contains("--toggle-in-flight") {
                await TestPreferences.$showInApp.withValue(!LPLoadShowInApp()) {
                    await client.setManualActivation(true)
                    await client.preferencesChanged(resetManualActivation: false)
                    await client.handleAppForegroundChanged(false, revision: 2)
                }
            } else {
                // 在首个请求已送达、回执尚未产生时切去桌面，强制两份回执逆序返回。
                await client.handleAppForegroundChanged(false, revision: 2)
            }
        }
        switch scenario {
        case .sameStateThenFailure:
            // 第 10 次离开应用时，12 先于 11 到达，最终仍在桌面。
            await client.handleAppForegroundChanged(false, revision: 12)
            await client.handleAppForegroundChanged(true, revision: 11)
            interrupt(epoch: "fifth", failedReads: 2)
            throw Failure.unavailable
        case .staleFailure:
            await client.handleAppForegroundChanged(false, revision: 14)
            throw Failure.unavailable
        case .wrongEpoch:
            epoch = "sixth"
            return PetHUDStatus(epoch: epoch, summary: "不能采纳跨轮回执")
        case .pollDuringSubmit:
            await client.refresh()
        case .manualThenRestart:
            epoch = "seventh"
            throw Failure.unavailable
        case .toggleDuringRestart:
            // 新实例已被识别，首次配置还未确认。不能向旧实例投递任何请求。
            await client.setManualActivation(true)
            await TestPreferences.$showInApp.withValue(true) {
                await client.preferencesChanged(resetManualActivation: false)
            }
        case nil:
            break
        }
        return PetHUDStatus(epoch: epoch, summary: String(request.intentSequence))
    }
}

@main
enum PetVisibilityCheck {
    static func main() async {
        var visibility = PetHUDVisibility()
        func check(_ uiKit: Bool, _ bridge: Bool?, _ wanted: Bool?, _ revision: UInt64?) {
            let result = visibility.update(uiKitForeground: uiKit, bridge: bridge)
            precondition(result?.foreground == wanted && result?.revision == revision)
        }
        check(true, nil, true, 1)
        check(true, true, nil, nil)
        check(true, false, false, 2)
        check(true, false, nil, nil)
        check(true, true, true, 3)
        check(false, true, false, 4)
        check(false, nil, nil, nil)
        check(true, nil, true, 5)
        check(true, false, false, 6)
        check(true, nil, true, 7)

        let client = PetHUDSupervisor.shared
        let service = ApelinService.app
        let sensitive = LPLoadEnabled() && !LPLoadShowInApp()
        await client.handleAppForegroundChanged(true, revision: 1)
        await client.start()
        let afterStart = await client.settingsStatus()
        if CommandLine.arguments.contains("--toggle-in-flight") {
            let wasShown = LPLoadShowInApp()
            let expectedFlags: [Bool?] = wasShown ? [true, false, false] : [false, true]
            let expectedStates: [Bool?] = wasShown ? [true, true, false] : [true, true]
            let requests = await service.requests
            let reads = await service.statusReads
            precondition(requests.map(\.showInApp) == expectedFlags, "首个回执不能覆盖刚保存的应用内显示开关")
            precondition(requests.map(\.applicationInForeground) == expectedStates, "仅在关闭应用内显示时补发桌面状态")
            precondition(reads == 1 && requests.allSatisfy { $0.expectedEpoch == "first" && $0.manualActivation == nil },
                         "未确认轮次不能接收手动点击或重复读取")
            precondition(afterStart.summary == String(expectedFlags.count))
            print("首轮配置期间切换应用内显示回归通过")
            return
        }
        precondition(afterStart.summary == (sensitive ? "2" : "1"), "迟到的初次配置不得覆盖新状态")
        await client.handleAppForegroundChanged(true, revision: 1)
        await client.handleAppForegroundChanged(false, revision: 3)
        let initial = await service.requests
        let expectedForeground: [Bool?] = sensitive ? [true, false] : [true]
        precondition(initial.map(\.applicationInForeground) == expectedForeground)
        precondition(initial.allSatisfy { $0.showInApp == LPLoadShowInApp() && $0.enabled == LPLoadEnabled() })

        await service.restart()
        await client.handleAppForegroundChanged(true, revision: 5)
        await client.handleAppForegroundChanged(false, revision: 4)
        let final = await service.requests
        precondition(final.count == initial.count + (sensitive ? 1 : 0))
        precondition(final.last?.applicationInForeground == true)
        precondition(final.last?.expectedEpoch == (sensitive ? "second" : "first"))
        let readsBefore = await service.statusReads
        await service.interrupt()
        await client.handleAppForegroundChanged(false, revision: 6)
        let restored = await service.requests
        let readsAfter = await service.statusReads
        precondition(readsAfter - readsBefore == (sensitive ? 2 : 0), "仅在影响显示时重读，首次失败只补读一次")
        precondition(restored.count == final.count + (sensitive ? 1 : 0))
        if sensitive {
            precondition(restored.last?.expectedEpoch == "third" && restored.last?.applicationInForeground == false,
                         "连接恢复后仅发送最后的后台状态")
        }
        await client.handleAppForegroundChanged(true, revision: 7)
        await service.interrupt(epoch: "fourth", failedReads: 3)
        let previous = await service.requests
        let baseline = await service.statusReads
        await client.handleAppForegroundChanged(false, revision: 8)
        let fastReads = await service.statusReads
        precondition(fastReads - baseline == (sensitive ? 2 : 0))
        let tick = ProcessInfo.processInfo.systemUptime + 6
        await client.retryPendingVisibility(revision: 7, now: tick)
        let staleReads = await service.statusReads
        precondition(staleReads == fastReads, "迟到的前台通知不能触发补读")
        await client.retryPendingVisibility(revision: 8, now: tick)
        await client.retryPendingVisibility(revision: 8, now: tick + 0.1)
        await client.retryPendingVisibility(revision: 8, now: tick + 4.99)
        let failedReads = await service.statusReads
        let pending = await service.requests
        precondition(failedReads - fastReads == (sensitive ? 1 : 0) && pending.count == previous.count,
                     "连续断线时五秒内只补读一次，读不到新轮次不能提交")
        await client.retryPendingVisibility(revision: 8, now: tick + 5)
        await client.retryPendingVisibility(revision: 8, now: tick + 10)
        let recovered = await service.requests
        let totalReads = await service.statusReads
        precondition(totalReads - failedReads == (sensitive ? 1 : 0), "恢复后相同回报不能继续重读")
        precondition(recovered.count == previous.count + (sensitive ? 1 : 0))
        if sensitive {
            precondition(recovered.last?.expectedEpoch == "fourth" && recovered.last?.applicationInForeground == false,
                         "留在桌面跨过多次断线后只向新轮次发送一次后台状态")
            await checkInterleavings(client: client, service: service)
        }
        print("桌宠可见性、回执乱序、去重、连续断线恢复和手动点击隔离回归通过")
    }

    private static func checkInterleavings(client: PetHUDSupervisor, service: PetVisibilityService) async {
        await client.handleAppForegroundChanged(true, revision: 9)
        let initialReads = await service.statusReads
        let initial = await service.requests
        await service.interleave(.sameStateThenFailure)
        await client.handleAppForegroundChanged(false, revision: 10)
        let interrupted = await service.requests
        let fastReads = await service.statusReads
        precondition(interrupted.count == initial.count + 1 && fastReads == initialReads + 2,
                     "同状态的新通知不能打断原切换的两次补读")
        let tick = ProcessInfo.processInfo.systemUptime + 6
        await client.retryPendingVisibility(revision: 10, now: tick)
        let afterOldTick = await service.statusReads
        precondition(afterOldTick == fastReads, "补读只能使用最新通知")
        await client.retryPendingVisibility(revision: 12, now: tick)
        await client.retryPendingVisibility(revision: 12, now: tick + 5)
        let restored = await service.requests
        let reads = await service.statusReads
        precondition(reads == fastReads + 1 && restored.count == interrupted.count + 1)
        precondition(restored.last?.expectedEpoch == "fifth" && restored.last?.applicationInForeground == false,
                     "同状态乱序后只向新宿主交付最后的桌面状态")

        await service.interleave(.staleFailure)
        await client.handleAppForegroundChanged(true, revision: 13)
        await client.retryPendingVisibility(revision: 14, now: tick + 10)
        let latest = await service.requests
        let accepted = await client.settingsStatus()
        let afterFailure = await service.statusReads
        precondition(latest.count == restored.count + 2 && afterFailure == reads)
        precondition(latest.last?.applicationInForeground == false && latest.last.map { String($0.intentSequence) } == accepted.summary,
                     "迟到的失败不能清空新状态或重启补读")

        await service.interleave(.wrongEpoch)
        await client.handleAppForegroundChanged(true, revision: 15)
        let confirmed = await service.requests
        let afterRestart = await service.statusReads
        let status = await client.settingsStatus()
        precondition(confirmed.count == latest.count + 2 && afterRestart == afterFailure + 1)
        precondition(confirmed.last?.expectedEpoch == "sixth" && confirmed.last?.applicationInForeground == true)
        precondition(confirmed.last.map { String($0.intentSequence) } == status.summary, "跨轮回执必须先重读再配置")

        await service.interleave(.pollDuringSubmit)
        await client.handleAppForegroundChanged(false, revision: 16)
        let afterPoll = await service.requests
        let pollReads = await service.statusReads
        precondition(afterPoll.count == confirmed.count + 1 && pollReads == afterRestart,
                     "设置页轮询不能抢在回执之前补发显示配置")

        await service.interleave(.manualThenRestart)
        await client.setManualActivation(true)
        await client.retryPendingVisibility(revision: 16, now: tick + 15)
        let afterManual = await service.statusReads
        precondition(afterManual == pollReads, "单独的手动点击失败不启动显示重试")
        await client.handleAppForegroundChanged(true, revision: 17)
        await client.retryPendingVisibility(revision: 17, now: tick + 20)
        let final = await service.requests
        let finalReads = await service.statusReads
        precondition(final.count == afterPoll.count + 2 && finalReads == pollReads + 1)
        precondition(final.compactMap(\.manualActivation) == [true] && final.last?.expectedEpoch == "seventh",
                     "换轮后不能重放先前的点击")
        precondition(final.last?.applicationInForeground == true)
        let rejectedBefore = await service.rejectedEpochs
        await service.interrupt(epoch: "eighth", failedReads: 0)
        await service.interleave(.toggleDuringRestart)
        await client.refresh()
        let rejectedAfter = await service.rejectedEpochs
        let latestRequests = await service.requests
        let restartReads = await service.statusReads
        let afterToggle = await client.settingsStatus()
        let newHost = latestRequests.dropFirst(final.count)
        precondition(rejectedAfter == rejectedBefore && restartReads == finalReads + 1,
                     "读到新宿主后不得继续使用旧轮次，也不应重复读取")
        precondition(newHost.count == 2 && newHost.allSatisfy { $0.expectedEpoch == "eighth" && $0.manualActivation == nil })
        precondition(newHost.first?.showInApp == false && newHost.last?.showInApp == true)
        precondition(newHost.last.map { String($0.intentSequence) } == afterToggle.summary,
                     "新宿主首轮回执晚到时，保留更晚保存的开关")
        precondition(zip(latestRequests, latestRequests.dropFirst()).allSatisfy { pair in
            pair.0.intentSequence < pair.1.intentSequence
        })
    }
}
