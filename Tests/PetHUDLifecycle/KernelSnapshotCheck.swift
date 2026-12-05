import CAppProcessIdentity
import Darwin
import Foundation

/// 在具备完整 Swift 环境时直接调用生产桥；本机不能执行此 Swift 回归。
@main
struct PetKernelSnapshotCheck {
    private static var assertions = 0

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        assertions += 1
        precondition(condition(), message)
    }

    private final class SmallStackContext {
        let expected: AppProcessKernelSnapshot
        var passed = false

        init(_ expected: AppProcessKernelSnapshot) { self.expected = expected }
    }

    private static func checkSmallStack(_ own: AppProcessKernelSnapshot) {
        let context = SmallStackContext(own)
        let retained = Unmanaged.passRetained(context)
        defer { retained.release() }
        var attributes = pthread_attr_t()
        require(pthread_attr_init(&attributes) == 0, "创建 Swift 小栈线程属性")
        defer { pthread_attr_destroy(&attributes) }
        require(pthread_attr_setstacksize(&attributes, 64 * 1024) == 0, "Swift 回归也固定 64 KiB 栈")
        require(pthread_attr_setguardsize(&attributes, Int(getpagesize())) == 0, "Swift 小栈线程保留保护页")
        var thread: pthread_t?
        let started = pthread_create(&thread, &attributes, { raw in
            guard let raw else { return nil }
            let context = Unmanaged<SmallStackContext>.fromOpaque(raw).takeUnretainedValue()
            for _ in 0 ..< 16 {
                guard let current = AppProcessKernelSnapshot.read(pid: getpid()),
                      current.isSameProcess(as: context.expected), !current.hasExited,
                      current.arguments == context.expected.arguments,
                      current.withNativeSnapshot({ APProcessSnapshotEqual($0, $0) }),
                      !current.stillOwnsPeer(on: -1)
                else { return nil }
                let copies = Array(repeating: current, count: 8)
                guard copies.allSatisfy({ $0.isSameProcess(as: context.expected) }) else { return nil }
            }
            context.passed = true
            return nil
        }, retained.toOpaque())
        require(started == 0, "启动 Swift 小栈回归线程")
        guard let thread else { preconditionFailure("小栈线程没有返回句柄") }
        require(pthread_join(thread, nil) == 0, "等待 Swift 小栈读取与快照复制回归")
        require(context.passed, "小栈可反复读取并复制内核快照，不借大型值临时量")
    }

    static func main() {
        require(MemoryLayout<AppProcessKernelSnapshot>.size < 1024, "Swift 快照只持有小型只读句柄，不内嵌 C 大数组")
        guard let own = AppProcessKernelSnapshot.read(pid: getpid()),
              let again = AppProcessKernelSnapshot.read(pid: getpid())
        else { preconditionFailure("生产读取器应能读取回归程序自身") }
        require(own.identity.pid == getpid(), "桥接保留真实 PID")
        require(own.arguments == CommandLine.arguments, "桥接参数完整且不含环境变量")
        require(own.identity.role == .application, "无保留角色参数时为主应用角色")
        require(own.isSameProcess(as: again), "连续内核快照一致")
        require(own.identity == again.identity, "模型身份与内核快照一致")
        require(!own.hasExited, "当前存活实例不能被桥接成退出成功")
        require(own.withNativeSnapshot { APProcessSnapshotEqual($0, $0) }, "传输借用原始快照但不从报文构造身份")
        require(AppProcessKernelSnapshot.read(pid: 0) == nil, "不能读取 PID 0")
        require(AppProcessKernelSnapshot.read(pid: 1) == nil, "不能把 launchd 当作应用")
        require(AppProcessKernelSnapshot.read(pid: -1) == nil, "非法 PID 不能成为角色证据")
        require(AppProcessKernelSnapshot.peer(on: -1) == nil, "无效 socket 不回退到本进程")
        require(AppProcessKernelSnapshot.read(auditToken: audit_token_t()) == nil, "空审计 token 不回退到 PID 或路径")
        require(!own.stillOwnsPeer(on: -1), "无效 socket 不接受旧缓存")
        require(!own.isTrustedApplicationExecutable(""), "空路径拒绝")
        require(!own.isTrustedApplicationExecutable("relative/app"), "相对可执行路径拒绝")
        require(!own.isTrustedApplicationExecutable(own.executable + "\u{0}suffix"), "嵌入 NUL 先拒绝")
        require(!own.isTrustedApplicationExecutable(own.executable + "/missing"), "不存在的路径拒绝")
        require(PetHUDPeerBinding(hud: own, application: own, expectedExecutable: own.executable) == nil,
                "同一主应用 PID 不能同时冒充桌宠端")
        let copy = own
        require(own.withNativeSnapshot { left in copy.withNativeSnapshot { left == $0 } },
                "复制快照共享同一不可变堆存储，借用期间所有者保持存活")
        checkSmallStack(own)
        print("桌宠生产 Swift 内核桥回归：\(assertions) 项断言通过；未启动实际桌宠。")
    }
}
