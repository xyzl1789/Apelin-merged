extension BuiltInSkills {
    static let iosRuntimeDebugging = SkillDocument(
        name: "apelin-ios-runtime-debugging",
        description: "在授权范围内调试并验证据 iOS App 的本地逻辑：先判断判定发生在哪个进程与哪一层，用 LLDB 附加、自有注入探针与 xyzprobe 取证，并按编译、安装、加载、命中、业务效果逐级验收。",
        body: #"""
        # 在设备上逆向并调试授权的 iOS App

        先判断判定发生在哪个进程、哪一层，再选工具。构建、安装、加载、命中与业务效果要
        分开验收，任何一级都不能替后一级背书。静态分析（反编译、CFG、引用、ObjC 头文件）
        用 apelin-reverse-analysis 的扩展工具；Frida 用 apelin-frida-debugging，包括它的
        ObjC 桥部分；本技能讲 LLDB、自有注入探针、xyzprobe 与验收纪律。

        ## 一、先判断可攻性

        不要先反汇编。先回答四个问题：

        1. 判定依据在本地还是远程：关键操作是否发请求、结果是否由服务端返回。服务端权威时，
           改本地 UI 不等于功能可用；先证实服务端与客户端的边界。
        2. 凭证或令牌是明文还是加密：在授权范围内看钥匙串、UserDefaults、文件与网络响应；
           不把秘密写进日志、技能或提交记录。
        3. 判定在哪个进程：App UI、设置面板、共享框架、后台 daemon 各持一段状态；查 bundle ID、
           可执行文件与 PID，确认操作的进程。
        4. 校验是单点还是分散、是否绑定设备或账号：从调用栈、符号、交叉引用与运行时读值找入口；
           一个函数不代表所有调用者；记录样本版本、架构与 Mach-O UUID。

        ## 二、工具顺序

        LLDB（能附加时）→ 自有注入探针（附加不了，或要覆盖启动期、高频调用）→ 定点静态分析
        （apelin-reverse-analysis）。不要为了“看起来深入”跳过能力判断直接上静态。

        ## 三、LLDB

        先用设备支持的进程枚举找到 PID（`icli proc list`，先读它的帮助），确认 PID 对应的是
        要调查的进程；App 与后台 daemon 可能是不同进程。附加其他进程需要相应权限，用有权限的
        调试环境，不用普通身份绕过 task_for_pid。

        ```sh
        lldb -b \
          -o "process attach --pid <PID>" \
          -o "bt" \
          -o "register read x0 x1" \
          -o "detach" \
          -o "quit"
        ```

        ```text
        breakpoint set -n '-[ClassName method:]'
        breakpoint set -r <正则>
        register read x0 x1
        frame variable
        memory read <地址>
        watchpoint set expression -- <表达式>
        expr -l objc -O -- (id)[[NSProcessInfo processInfo] processName]
        ```

        - 每次都以 attach、断点、表达式的实际结果为证据；命令存在不等于能调试所有进程。
        - 本机是 attach 路线；`process launch`／`run` 不可用时，要早期入口就在自己的测试构建里
          用 constructor 自停（如 `raise(SIGSTOP)`），附加后再继续。不对生产或他人进程这样做。
        - 某个 PID attach 失败先换到实际负责业务的其他进程，并标注该结论仍缺运行时证据；
          不在同一条失败路线上反复重试。
        - 表达式在目标进程里执行，优先只读；不要为验证而调用会改状态的方法。

        ## 四、自有注入探针

        只在授权目标里使用自己的探针；`MSHookMessageEx`／`MSHookFunction` 要已知类、方法签名、
        调用约定与已加载镜像，并且先做单一 hook 与对照组。

        - 日志用 `os_log`；分别记录“安装成功”和“实际命中”，实时监听。启动 marker 通常只在
          进程开始时出现一次，错过不能从日志历史补读。
        - Hook 会改变栈形状、时序、对象生命周期和完整性检查结果；先做纯透传基线，再每次只加
          一个观测动作。
        - 打桩必须保持 ABI：返回值、参数、寄存器约定；注意子类继承、类方法与实例方法、
          结构体参数与返回值、热重载导致的重复安装与层叠转发。
        - 过滤器按 bundle 与可执行文件分别声明；只让 tweak 进入 UI 进程，不能证明 daemon 已被注入。

        ## 五、xyzprobe

        本机 CLI 探针，适合“LLDB 附不上、Frida 也起不来”时做运行期注入，以及离线打补丁和
        轻量静态速查。命令以实际安装版的帮助为准（本机为 1.0.1）：

        ```sh
        xyzprobe                 # 帮助
        xyzprobe status          # 注入开关、守护进程与 filter
        xyzprobe ping            # 探活
        xyzprobe on <bundleid>   # 只注入该 App，下次启动生效
        xyzprobe off             # 关闭注入，可能结束目标 App
        xyzprobe analyze <bundleid>   # 关键词扫描，需 root

        xyzprobe macho <Mach-O> [--arch arm64e|arm64] [--json]
        xyzprobe classes <Mach-O> [--class <类名>] [--json]
        xyzprobe xref <Mach-O> <0x地址|符号名|sel:selector|str:子串> [--arch ...] [--json]
        xyzprobe vm2off <Mach-O> <hex地址>
        xyzprobe off2vm <Mach-O> <hex偏移>
        xyzprobe patch <副本> <目标> <hexword...>   # 或 --ret-true／--ret-false／--ret／--nop
        ```

        - `status` 只证明开关与 filter 状态；`on` 只证明目标设置完成，都不证明 dylib 已加载或
          hook 命中。用启动 marker、逐次调用日志或可观察行为另行验证。`off` 可能结束目标 App，
          先保存工作。
        - `patch` 输出 `<文件>.patched` 并自动重签；只对授权副本操作，改前存原文件哈希，改后
          核对目标字节、反汇编与签名，再隔离验证行为。补丁包安装成功不等于目标进程用了它。
        - `xref` 的 ADR 与 64 位 LDR literal 结果是候选，不说明运行时走到，也不说明找到了关键函数。
        - 静态速查够用就停，不必为展示而跑全部命令。

        ## 六、daemon 与加载时序

        respring 不保证重启某个 daemon：要重新枚举 PID 与启动时间，确认它真的换了进程。
        确认加载时先开始监听日志，再让目标进程重启，并给它留足启动时间；marker、hook 日志为空
        时先检查监听窗口、进程是否运行、过滤器是否匹配，空日志不是“从未调用”的证据。

        ## 七、验收链与常见误判

        逐级记录，不能跨级推断：

        1. 编译成功（build ID、bootstrap／架构、与桩代码相关的警告）。
        2. 安装成功（包版本与落盘文件；必要时把落盘 dylib 与本次产品做哈希比对）。
        3. 目标进程确实重启或启动（新 PID、启动时间）。
        4. 加载 marker 在监听窗口内出现。
        5. hook 命中或断点命中出现。
        6. 用户关心的真实行为变化出现，且未触发崩溃、主动退出、watchdog 或后台服务停止。

        进程消失却没有 crash report 时，先找 voluntary exit／SIGKILL／进程状态证据，再下结论。
        build + install 不等于 loaded，loaded 不等于命中，命中不等于功能成功；用干净配置作对照。

        ## 八、停止条件

        - 判定在服务端，或只改 UI 不改变业务功能。
        - 校验分散并互相交叉，单点改动没有证据表明是入口。
        - 目标附加不上，注入又被完整性机制拦住：记录可观察证据，停止盲试。
        - 关键逻辑不暴露到 Objective-C 且本机工具观察不到。
        - 同一种实验连续失败两次，或观测本身改变了目标行为：先改实验设计。
        - 没在实际目标版本上验证过的行为，统一标为“未验证”。

        ## 九、JS／WebView 场景的纪律

        目标逻辑在 WKWebView 或混合容器里时，先分清判定在 JS、原生桥还是服务端，再用
        第二至五节的工具定位宿主二进制、桥接类与 selector。复现动态值时坚持几条：

        - 先定交付物形态（纯算法、抽取函数、可运行客户端、页面生成值、分析报告），再动手。
        - 一次只改一个变量，保留未改动页面请求或已知正确值作对照。
        - 每个结论贴标签：observed（有命令与输出）、inferred、unverified、unknown；未覆盖即
          unknown，不是“不存在”。
        - 一次性 token、nonce、时间戳不要硬编码进可复用客户端，发送时再算。
        - 验收看业务响应数据，不看 HTTP 200；Hook 用完必须卸载，并用干净环境产出对照值。
        - 不在越狱设备上假设有浏览器、Playwright 或 Node；需要真实运行时就用目标 App 自己的
          WebView，并用第四节或第五节的探针取证据。
        """#,
    )
}