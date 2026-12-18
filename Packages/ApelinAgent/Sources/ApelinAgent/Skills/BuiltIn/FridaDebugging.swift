extension BuiltInSkills {
    static let fridaDebugging = SkillDocument(
        name: "apelin-frida-debugging",
        description: "在越狱 iOS 上使用 Frida 调试授权目标：检查本机服务与 Python 依赖，按已安装 frida-server 的版本适配、签名 Python 绑定，处理 roothide／rootless 路径和 Frida 17 的附加、ObjC 桥接及崩溃边界。",
        body: #"""
        # 在设备上使用 Frida 调试

        在本机 Python 上使用 Frida 时先明确选择 backend，再附加明确授权的目标。
        `frida.get_local_device()` 选择 `local` backend，不等同于连接本机 frida-server 的
        socket backend；一条 backend 上进程枚举成功，不能证明另一条 backend 的 attach 可用。
        这是按需读取的操作技能，不是内置 Frida 引擎，不会随应用更新自动安装依赖。
        先区分 helper 启动、socket 服务端判定与目标进程 attach；Frida 不能把服务端拒绝变成真正授权。

        ## 权限、路径与修改范围

        - 只调试用户授权的目标，不附加 Apelin、会话宿主或正在工作的智能体进程。
        - 路径遵循 apelin-bootstrap-paths；不记录当前 `.jbroot-…` 的解析结果。
        - 软件包依赖遵循 apelin-package-dependencies，不运行 apt、dpkg 或 sudo。
        - 系统依赖、`~/.local` 的 Python 依赖、系统 dist-packages 是不同的修改；
          写项目以外的路径前，先说清确切目录、已有内容及影响，等待用户明确同意。
        - 安装依赖时仅已批准的系统目录安装可使用 root。服务启停另按下文逐项授权。
          不用 root 下载、修改 wheel 或运行调试脚本。
        - 屏幕操作遵循 apelin-icli 和专用屏幕工具规则；自动解锁关闭时不能按 unlock。
          截图每次单独征求同意。Frida 不允许绕过屏幕审批或读取／输入设备密码。

        ## 一、先检查现有环境

        读取附件 `frida_ios_stage.py`，保存到项目内专用临时目录，或在明确同意后保存到
        `${TMPDIR:?}`。先运行 `python3 <脚本> --check`，只查询 Python、pip、ldid 和
        frida-server 的位置、版本。服务端从 PATH、Python 的安装前缀及相邻 sbin 查找，
        不固定写 `/var/jb`；roothide 的 `/usr/…` 是 bootstrap shell 的逻辑路径。

        按 apelin-icli 先读帮助，再查询服务进程；不在缺少服务时擅自启动或重启守护进程。
        另外单独检查 `python3 -m pip --version` 和现有 `import frida` 的版本与来源。
        Python 绑定必须与已安装的服务端版本匹配；已匹配则跳过安装。

        缺少系统包时，说明缺项及来源，让用户用包管理器安装，或按依赖技能请求安装：
        - Frida：软件包名 Frida，标识 `re.frida.server`，上游来源 `https://build.frida.re`；
          用户已有的兼容源可使用 `https://huayuarc.github.io`，不擅自指定或更换版本。
        - Python／ldid：使用当前 bootstrap 的 Procursus 来源；roothide 为
          `https://roothide.github.io/procursus`，rootless 为 `https://apt.procurs.us/`。
        安装成功、能导入、能连接、能附加与 Hook 命中要分别验证，不能互相替代。

        ### 每次按需启停服务

        1. 先读 `icli --help`、`icli svc --help` 和要用的子命令帮助。通过已安装服务的
           配置核实 frida-server 对应的 Label。下文的 `<标签>` 用这个值替换，不加域前缀，
           不从包名猜测。用 `icli svc status <标签>` 记录初始的加载、运行状态和实例。
           仅检查版本、准备依赖或无需服务端的操作都不启动服务。
        2. 服务已运行就复用，不重复启动。确认需要服务端且已加载、未运行时，用
           `icli svc start <标签>` 请求启动。随后用 `icli svc status <标签>` 确认运行。
           找不到服务、未加载或标签不明时，先让用户在原安装工具中核对服务配置。
        3. 成功、失败、超时和取消都要收尾。释放本次脚本和连接，确认是否还有任务使用。
           本次启动且确定不再使用时，用 `icli svc stop <标签>` 关闭。若服务原本就在运行、
           实例已变化或有其他使用者，先说明影响，确认可以停止再操作。
        4. 关闭后立即用 `icli svc status <标签>` 检查，稍后再查一次。KeepAlive 可能让
           服务自动重启。若仍在运行或查不到结果，如实告知用户，不反复强停、不改常驻设置。
           断开调试连接并不会关闭服务。结束时说明服务是否已关闭，若保留则说明原因。

        所有 icli 调用都用 `shell_run` 的 `argv`。状态查询用 mobile。启动、停止分别遵循
        apelin-icli 的授权要求，执行前说明具体命令、需要 root 的原因及影响，取得用户对
        该操作的明确同意后才用 `root: true`。启动前可一并说明本次预计的收尾命令，确认
        两项均获授权。只有启动授权时，收尾仍须取得停止授权。偏好不代表授权。

        ## 二、准备匹配的 Python 绑定

        普通 PyPI wheel 不能直接视为 iOS 原生扩展。上游方案下载与服务端同版本的
        `macosx_11_0_arm64`／`abi3` wheel，再对 `_frida.abi3.so` 做定点适配：
        改 `LC_BUILD_VERSION` 为 iOS 12.0、去掉框架的 Versions 路径、把 AppKit 改为
        弱链接 UIKit，并弱化相关导入和 `_NSZeroRect`，最后 `ldid -S` 签名。
        这不是通用 macOS 转 iOS 工具，写入最低版本字段也不证明 iOS 12 兼容性。

        先确认 pip 与 `typing_extensions` 是否缺少；脚本可能经 `ensurepip --user`
        或 pip 的 `--user` 写入 `~/.local`，必须先得到对此修改的明确同意。
        已有 pip 不升级；Python 低于 3.11 且缺少 typing_extensions 时才补依赖。
        下载不使用 pip 缓存；本次临时构建依赖用完按用户要求清理，不擅自卸载原有包。

        以 mobile 执行：

        ```sh
        python3 <脚本> --target "${TMPDIR:?}/apelin-frida-<本次唯一标记>"
        ```

        `--target` 必须是当前临时根目录下全新的直接子目录，名称以 `apelin-frida-`
        开头；已存在的目录、文件或链接一律拒绝，不递归清空旧路径。
        支持 `--index-url https://<镜像>`；`--version` 仅用于明确匹配的版本，不用于
        绕过服务端缺失或猜测兼容性。脚本拒绝胖文件、链式 fixups、未知绑定指令、
        非法命令边界、ZIP 越界路径和符号链接；失败时停止，不降低检查强行导入。
        不在暂存目录运行原生扩展，签名成功只是暂存完成，不等于可导入。

        ## 三、安装前先取得用户对确切系统路径的同意

        roothide 可能阻止从 mobile 可写位置映射原生扩展，因此上游使用 Python
        `sys.path` 已有的、root 所有的系统 dist-packages。rootless 同样先解析 Python
        的实际安装目录，不固定套用 roothide 的 `/usr` 拼写。

        1. 读取 `sys.path`，找实际存在、root 所有且组／其他用户不可写的系统
           dist-packages；规范化路径后按组件检查，拒绝链接、用户站点、根目录及未知路径。
        2. 列出暂存中的 `frida` 和对应 `frida-*.dist-info`，确认只有这些成员会安装；
           列出现有同名绑定和版本元数据。将确切目标及是否替换原绑定告知用户并等待同意。
        3. 获准后才请求 root；重新验证路径与目录权限，在目标目录内创建本次唯一的私有
           事务目录，复制到其中，拒绝任何链接／特殊文件，设 root:wheel 且组／其他用户
           不可写。不要在 root 步骤下载、执行暂存代码或使用普通 pip 安装。
        4. 在同一文件系统内将旧 `frida` 与其版本元数据重命名到唯一备份目录，再把新副本
           重命名到位；记录每个成功动作。任一步失败就把本次已放置成员移回事务目录，
           再恢复旧成员。保留备份和失败现场，绝不先 `rm -rf` 旧安装。
        5. 只清理本次自己创建且已经确认为空的事务目录。备份由用户确认新绑定可用后决定
           是否删除；所有 shell 删除／移动／覆盖路径中的变量都必须有 `${name:?}` 守卫。

        安装后恢复 mobile，确认导入位置、版本和服务器一致，再连接本机服务枚举进程。
        若失败，保留旧绑定及错误证据；不能因为安装完成就说 Frida 已经可用。
        本技能不提供绕过系统目录写入审批的一键安装入口。

        ## 四、附加与 Frida 17

        - 附加前提是目标 PID 当前可被调度且 backend 有权限；进程枚举成功只证明服务端看见它，
          不证明目标未被 iOS 挂起。UI App 在前台通常更容易保持可运行，可降低后台挂起导致的
          attach 超时，但前台不是 Frida API 的硬性条件。后台 App 可按当前 PID 尝试一次；
          若超时，先核对进程仍存活，不连续重试；用户同意且可操作时，可带到前台后再做一次
          有目的的诊断。daemon／extension 不要求前台界面，但同样要确认其进程仍可附加。
          前台状态查询失败本身也不等于不能附加。
        - 读取 `icli app running`，按 `bundle_id` 取当前 PID，避免同名可执行文件附加错目标。
          icli 命令先读帮助；屏幕能用专用工具时优先使用专用工具。
        - 场景保活开启时，系统独立 `icli app frontmost` 可能因 `several_focal_apps`
          返回未验证；它与内置屏幕工具使用的固定库可能不是同一实现。不要把该命令
          成功作为附加门禁：通过 `icli app running` 按 bundle ID 与可执行文件核实
          当前 PID 后，按下文执行一次有界附加。屏幕操作仍经过专用工具的真实前台校验，
          不能为让调试继续而强制指定前台或绕过屏幕授权。
        - `frida.get_local_device()` 走 `local` backend；它的进程枚举成功，不代表 attach
          成功，也不代表本机 frida-server 的 socket backend 有问题。若 local attach 明确卡在
          helper 启动，而绑定提供下例 API，可单独用 socket-only backend 验证服务端路径：

          ```python
          manager = frida.DeviceManager.with_socket_backend_only()
          device = manager.get_device("socket")
          processes = device.enumerate_processes()
          session = device.attach(pid, realm="native")
          ```

          此 API 已在 Frida 17.30.0 验证；先用 `icli app running` 按 bundle ID 取得新 PID，
          分别记录 socket 设备可用、进程枚举、attach 和后续脚本结果。UI App 若可能被挂起，
          可先带到前台增加稳定性，但这不是前置条件；daemon／extension 不要求前台状态。
          若前台查询无法确认，仍可对核实后的 PID 做一次 attach 测试，并如实记录结果。
          如果绑定没有该 API，不要猜 API 或升级绑定来绕过版本匹配。socket-only 只换连接
          backend，不修复 helper、不绕过服务端授权；attach 超时先核对目标进程状态，停止
          连续重试，并保留错误证据。不要为诊断擅自重启 frida-server 或改写 helper。
        - Frida 17 核心运行时不默认携带 ObjC／Swift 桥；需要时显式加载
          `frida-objc-bridge` 或对应 Swift 桥。桥未加载的顶层异常会让 `rpc.exports`
          尚未注册，不能把“找不到 RPC 方法”直接归咎于目标 App。
        - 旧静态 `Module.getExportByName` 改用 `Module.getGlobalExportByName` 或
          `Module.findGlobalExportByName`。Python 绑定安装脚本不负责 JS 桥的打包。
        - 连接关闭时先读取崩溃报告；尤其关注 `EXC_GUARD`、`GUARD_TYPE_MACH_PORT`
          和 `thread_swap_exception_ports`。附加成功不代表后续调用、内存读取或 Hook 安全；
          本技能只记录诊断方式，不声称修复或绕过这种系统保护。
        - 临时脚本退出前用 try/finally 卸载脚本并 `session.detach()`，核对目标仍存活。
          先做只读连接验证，随后单独请求执行／Hook 实验，不把通用探针称为无副作用。

        上游最小探针分层检查：附加 PID → 加载 JS → 查询 getpid 导出 → NativeFunction
        调用 → Interceptor 临时 Hook 与命中计数 → 主模块内存读取 → RPC 返回 → 清理。
        这些步骤会在目标进程执行代码，必须限于用户授权的目标，逐项记录实际结果。
        本地离线回归只测试脚本的解析与目录保护，不证明上述真机行为通过。

        ## 五、Objective-C／Swift 桥

        Frida 17 的核心运行时不带 ObjC／Swift 桥，GumJS 里没有全局 `ObjC`。要用类、协议、
        发消息或按选择器 Hook，必须显式加载 `frida-objc-bridge`；它只在 npm 发布，不随
        frida-server 附带，也不在任何系统包管理器里。桥没加载时顶层异常会让 `rpc.exports`
        根本没注册，不能因此断定目标 App 有问题。

        ### 取桥与拍平

        8.x 的包是 ESM（`index.js` 里 `import ... from './lib/api.js'`），GumJS 直接加载会因
        `import` 失败。先按本技能开头的规则说明网络与文件写入，再取 npm 包：

        ```sh
        curl -sS -o bridge.tgz https://registry.npmjs.org/frida-objc-bridge/-/frida-objc-bridge-8.0.6.tgz
        ```

        附件 `frida_objc_bridge_flatten.py` 把解开的 `package/{index.js,lib/api.js,lib/fastpaths.js}`
        拼成单文件：去掉 `import` 与 `export default`，把 `export const/let/var/function/class`
        还原成同名声明。以 mobile 执行：

        ```sh
        python3 <脚本> --tgz bridge.tgz --out frida-objc-bridge.js
        ```

        输出文件已存在时脚本拒绝覆盖；版本号用来源明确、与服务端和绑定相近的那一个，
        不猜“最新”。

        ### 用法

        桥与自己的脚本必须拼成同一份 source；`runtime` 是桥顶层的全局对象：

        ```python
        script = session.create_script(bridge_src + "\n" + user_src, name="bridge-test")
        script.load()
        ```

        ```js
        runtime.available            // 目标是否有 ObjC 运行时
        runtime.classes.FridaTest    // 类；isKindOfClass 之类判断给字符串
        runtime.protocols.Xxx
        const FridaTest = runtime.classes.FridaTest;
        FridaTest.$className; FridaTest.$superClass.$className; FridaTest.$ownMethods;
        const obj = FridaTest.alloc().init();
        obj.addOne_(5);              // 选择器冒号变下划线
        const impl = FridaTest['- addOne:'].implementation;
        Interceptor.attach(impl, { onEnter() { hits += 1; } });
        ```

        - 方法对象的 `.name` 返回 `"m"`，不是选择器；判断方法用 `$ownMethods`、`$methods`
          或 `FridaTest['- sel:']`。
        - 桥会缓存类与 msgSend 的签名；目标里新建类之后要重新取 `runtime.classes`。
        - 8.x 没有全局 `ObjC`，只有 `runtime`；取不到就如实记录，不猜 API、不为绕过而换桥版本。

        ### 验收顺序

        附加 → `available` → 类／方法枚举 → `alloc/init` 发消息拿回值 → `Interceptor.attach`
        实际命中计数 → `unhook()` → `script.unload()` → `session.detach()`；目标继续输出日志
        才算干净收尾。自测目标用自己编译并 `ldid` 签名的 ObjC 程序（签名规则见
        apelin-device-executables），不拿系统进程试桥。桥与服务端某一版本组合下的实测
        结果写进当次记录，不在本技能里当作永久保证。
        """#,
        files: [
            "frida_ios_stage.py": fridaIOSStageScript,
            "frida_objc_bridge_flatten.py": fridaObjCBridgeFlattenScript,
        ],
    )

    // 来源：Luros v1.0.7 的同名脚本；保留适配方案，补暂存及输入边界。
    static let fridaIOSStageScript = #"""
    #!/usr/bin/env python3
    """暂存与已安装服务端匹配的 Frida Python 绑定；不写系统目录，不导入原生扩展。"""
    import argparse
    import glob
    import importlib.util
    import json
    import os
    import re
    import shutil
    import stat
    import struct
    import subprocess
    import sys
    import tempfile
    import zipfile
    from pathlib import PurePosixPath
    from urllib.parse import urlparse

    UIKIT = b"/System/Library/Frameworks/UIKit.framework/UIKit"
    WEAK_NAMES = {"_NSZeroRect"}
    DYLIB_CMDS = {0xC, 0x20, 0x8000001F, 0x80000018, 0x80000023}
    LC_BUILD_VERSION = 0x32
    LC_DYLD_INFO, LC_DYLD_INFO_ONLY = 0x22, 0x80000022
    LC_DYLD_CHAINED_FIXUPS = 0x80000034
    LC_LOAD_WEAK_DYLIB = 0x80000018
    MAX_BYTES = 256 * 1024 * 1024


    def require(ok, message):
        if not ok:
            raise ValueError(message)


    def uleb(b, i, end):
        value = shift = 0
        for _ in range(10):
            require(i < end, "绑定整数越界")
            byte = b[i]
            i += 1
            value |= (byte & 0x7F) << shift
            if not byte & 0x80:
                return value, i
            shift += 7
        raise ValueError("绑定整数过长")


    def weaken(b, off, size, ordinals, names):
        require(0 <= off <= len(b) and 0 <= size <= len(b) - off, "绑定数据越界")
        i, end, ordinal, symbol, name, hits = off, off + size, 0, None, None, set()
        while i < end:
            here = i
            op, imm = b[i] & 0xF0, b[i] & 0x0F
            i += 1
            if op == 0x10:
                ordinal = imm
            elif op == 0x20:
                ordinal, i = uleb(b, i, end)
            elif op == 0x30:
                ordinal = (imm | -16) if imm else 0
            elif op == 0x40:
                symbol = here
                stop = b.find(0, i, end)
                require(stop >= 0, "符号名称缺少结束字节")
                name = bytes(b[i:stop]).decode("utf-8")
                i = stop + 1
            elif op == 0x60:
                _, i = uleb(b, i, end)
            elif op in (0x70, 0x80):
                _, i = uleb(b, i, end)
            elif op in (0x90, 0xA0, 0xB0, 0xC0):
                if symbol is not None and (ordinal in ordinals or name in names):
                    hits.add(symbol)
                if op == 0xA0:
                    _, i = uleb(b, i, end)
                elif op == 0xC0:
                    _, i = uleb(b, i, end)
                    _, i = uleb(b, i, end)
            elif op == 0x00:
                ordinal, symbol, name = 0, None, None
            elif op == 0x50:
                pass
            else:
                raise ValueError("不支持的绑定指令 0x%02x，偏移 %d" % (op, here))
        for position in hits:
            b[position] |= 1
        return sorted(hits)


    def write_dylib(b, off, size, name_offset, cmd, path):
        raw = path + b"\0"
        require(name_offset + len(raw) <= size, "框架路径超过原命令空间")
        struct.pack_into("<I", b, off, cmd)
        b[off + name_offset:off + size] = raw.ljust(size - name_offset, b"\0")


    def patch_macho(data):
        # 在私有副本上完整检查，任何错误都不修改调用者交来的字节。
        b = bytearray(data)
        require(32 <= len(b) <= MAX_BYTES, "Mach-O 大小不支持")
        magic, cpu = struct.unpack_from("<Ii", b, 0)
        require(magic == 0xFEEDFACF and cpu == 0x0100000C, "只支持薄 arm64 Mach-O")
        count, command_bytes = struct.unpack_from("<II", b, 16)
        require(count <= command_bytes // 8 and command_bytes <= len(b) - 32, "加载命令表越界")
        end, off, commands = 32 + command_bytes, 32, []
        for _ in range(count):
            require(off + 8 <= end, "加载命令头越界")
            cmd, size = struct.unpack_from("<II", b, off)
            require(size >= 8 and size % 8 == 0 and size <= end - off, "加载命令长度非法")
            require(cmd != LC_DYLD_CHAINED_FIXUPS, "wheel 使用链式 fixups，需更新适配器")
            commands.append((cmd, off, size))
            off += size
        require(off == end, "加载命令数量与长度不一致")
        ordinal, weak_ordinals, info, log, platforms = 0, set(), None, [], 0
        for cmd, off, size in commands:
            if cmd == LC_BUILD_VERSION:
                require(size >= 24, "平台命令被截断")
                platforms += 1
                struct.pack_into("<II", b, off + 8, 2, 0x000C0000)
                log.append("平台标记改为 iOS 12.0")
            elif cmd in DYLIB_CMDS:
                require(size >= 24, "框架命令被截断")
                ordinal += 1
                name_offset = struct.unpack_from("<I", b, off + 8)[0]
                require(24 <= name_offset < size, "框架名称偏移非法")
                stop = b.find(0, off + name_offset, off + size)
                require(stop >= 0, "框架路径缺少结束字节")
                name = bytes(b[off + name_offset:stop]).decode("utf-8")
                if "/AppKit.framework/" in name:
                    weak_ordinals.add(ordinal)
                    write_dylib(b, off, size, name_offset, LC_LOAD_WEAK_DYLIB, UIKIT)
                    log.append("AppKit 改为弱链接 UIKit")
                else:
                    new = re.sub(r"(\.framework)/Versions/[A-Za-z]/", r"\1/", name)
                    if new != name:
                        write_dylib(b, off, size, name_offset, cmd, new.encode())
                        log.append("移除框架 Versions 路径")
            elif cmd in (LC_DYLD_INFO, LC_DYLD_INFO_ONLY):
                require(size >= 48 and info is None, "绑定信息命令非法或重复")
                info = off
        require(platforms == 1, "必须存在唯一的平台版本命令")
        require(info is not None or not weak_ordinals, "AppKit 导入缺少可处理的绑定信息")
        if info is not None:
            bind_off, bind_size, _, _, lazy_off, lazy_size = struct.unpack_from("<IIIIII", b, info + 16)
            hits = weaken(b, bind_off, bind_size, weak_ordinals, WEAK_NAMES)
            hits += weaken(b, lazy_off, lazy_size, weak_ordinals, WEAK_NAMES)
            log.append("弱化导入标记：%d" % len(hits))
        data[:] = b
        return log


    def server_path():
        candidates = [shutil.which("frida-server")]
        for prefix in (sys.prefix, os.path.dirname(os.path.dirname(os.path.realpath(sys.executable))), "/usr"):
            candidates.append(os.path.join(prefix, "sbin", "frida-server"))
        for path in candidates:
            if path and os.path.isfile(path) and os.access(path, os.X_OK):
                return os.path.realpath(path)
        raise ValueError("没有找到 frida-server；请先安装 Frida 软件包")


    def version_string(value):
        require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:[A-Za-z0-9.+-]*)", value) is not None, "服务端版本格式非法")
        return value


    def validate_target(value):
        require(value and "\0" not in value, "暂存路径为空或含 NUL")
        root = os.path.realpath(tempfile.gettempdir())
        raw = os.path.abspath(value)
        parent = os.path.realpath(os.path.dirname(raw))
        name = os.path.basename(raw)
        require(parent == root and name.startswith("apelin-frida-") and name != "apelin-frida-", "目标必须是临时根目录下以 apelin-frida- 开头的新目录")
        target = os.path.join(parent, name)
        require(not os.path.lexists(target), "暂存目标已经存在；不覆盖、不递归清理")
        return target


    def extract_wheel(path, target):
        with zipfile.ZipFile(path) as archive:
            members = archive.infolist()
            require(len(members) <= 4096 and sum(m.file_size for m in members) <= MAX_BYTES, "wheel 内容过大")
            names, roots = set(), set()
            for member in members:
                raw = member.filename
                parts = PurePosixPath(raw).parts
                mode = member.external_attr >> 16
                kind = stat.S_IFMT(mode)
                require(parts and not raw.startswith("/") and "\\" not in raw and "\0" not in raw and ".." not in parts, "wheel 包含越界路径")
                require(kind in (0, stat.S_IFREG, stat.S_IFDIR), "wheel 包含链接或特殊文件")
                normalized = raw[:-1] if member.is_dir() else raw
                require(normalized == str(PurePosixPath(raw)), "wheel 包含非规范路径")
                require(normalized not in names, "wheel 包含重复路径")
                names.add(normalized)
                roots.add(parts[0])
                require(parts[0] == "frida" or re.fullmatch(r"frida-[A-Za-z0-9.+_-]+\.dist-info", parts[0]), "wheel 包含不允许的顶层成员")
            require("frida" in roots and len(roots) == 2, "wheel 缺少唯一版本元数据或模块")
            archive.extractall(target)
        so = os.path.join(target, "frida", "_frida.abi3.so")
        require(os.path.isfile(so) and not os.path.islink(so), "wheel 缺少原生绑定")
        return so


    def ensure_pip_and_deps(index_url):
        pip = [sys.executable, "-m", "pip", "--disable-pip-version-check"]
        if importlib.util.find_spec("pip") is None:
            subprocess.check_call([sys.executable, "-m", "ensurepip", "--user"])
        if sys.version_info < (3, 11) and importlib.util.find_spec("typing_extensions") is None:
            command = pip + ["install", "--no-cache-dir", "--user", "typing_extensions"]
            if index_url:
                command += ["-i", index_url]
            subprocess.check_call(command)


    def download_wheel(version, index_url, directory):
        v = sys.version_info
        command = [sys.executable, "-m", "pip", "--disable-pip-version-check", "download", "frida==" + version,
                   "--no-cache-dir", "--no-deps", "--only-binary=:all:", "--platform", "macosx_11_0_arm64",
                   "--python-version", "%d%d" % (v.major, v.minor), "--implementation", "cp", "--abi", "abi3", "-d", directory]
        if index_url:
            command += ["-i", index_url]
        subprocess.check_call(command)
        wheels = glob.glob(os.path.join(directory, "frida-*.whl"))
        require(len(wheels) == 1, "下载结果不是唯一 wheel")
        return wheels[0]


    def main():
        parser = argparse.ArgumentParser(description="仅暂存 Frida 绑定；系统安装必须另行明确授权")
        parser.add_argument("--check", action="store_true", help="只查询环境，不导入或安装模块")
        parser.add_argument("--version", help="默认读取本机 frida-server 版本")
        parser.add_argument("--index-url", help="可选 HTTPS PyPI 镜像")
        parser.add_argument("--target", help="临时根目录下全新的 apelin-frida- 前缀目录")
        args = parser.parse_args()
        if args.check:
            server = server_path()
            print(json.dumps({"python": sys.version.split()[0], "pip": importlib.util.find_spec("pip") is not None,
                              "ldid": shutil.which("ldid"), "server": server,
                              "serverVersion": subprocess.check_output([server, "--version"], text=True, timeout=15).strip()}, ensure_ascii=False))
            return
        require(args.target, "必须指定 --target")
        target = validate_target(args.target)
        require(os.geteuid() != 0, "暂存步骤必须以 mobile 执行，不能用 root")
        if args.index_url:
            mirror = urlparse(args.index_url)
            require(mirror.scheme == "https" and mirror.hostname and not mirror.username and not mirror.password, "镜像必须是无凭据的 HTTPS 地址")
        server_version = version_string(subprocess.check_output([server_path(), "--version"], text=True, timeout=15).strip())
        version = version_string(args.version) if args.version else server_version
        require(version == server_version, "指定版本与本机 frida-server 不一致；不下载或修改依赖")
        require(shutil.which("ldid"), "缺少 ldid；不下载或安装绑定")
        os.mkdir(target, 0o700)
        ensure_pip_and_deps(args.index_url)
        # 只删除本次 tempfile 创建的下载目录，不删除调用者指定的输出目录。
        with tempfile.TemporaryDirectory(prefix=".download-", dir=target) as directory:
            wheel = download_wheel(version, args.index_url, directory)
            so = extract_wheel(wheel, target)
            with open(so, "rb") as source:
                data = bytearray(source.read(MAX_BYTES + 1))
            for line in patch_macho(data):
                print("适配：", line)
            with open(so, "wb") as output:
                output.write(data)
            os.chmod(so, 0o755)
            subprocess.check_call(["ldid", "-S", so])
        print("暂存完成（尚未安装或验证导入）：", target, "版本：", version)


    if __name__ == "__main__":
        try:
            main()
        except (ValueError, OSError, subprocess.SubprocessError, zipfile.BadZipFile) as error:
            raise SystemExit("Frida 暂存失败：" + str(error))
    """#

    // frida-objc-bridge 8.x 是 ESM，GumJS 加载不了 import：拼成单文件再交给 create_script。
    static let fridaObjCBridgeFlattenScript = #"""
    #!/usr/bin/env python3
    """把 frida-objc-bridge 的 npm 包拍平成一个 GumJS 可加载的源文件；不联网，不改原包。"""
    import argparse
    import os
    import sys
    import tarfile
    from pathlib import PurePosixPath

    MEMBERS = ("lib/api.js", "lib/fastpaths.js", "index.js")
    MAX_BYTES = 8 * 1024 * 1024
    PREFIXES = (
        ("export async function ", "async function "),
        ("export const ", "const "),
        ("export let ", "let "),
        ("export var ", "var "),
        ("export function ", "function "),
        ("export class ", "class "),
    )


    def require(ok, message):
        if not ok:
            raise ValueError(message)


    def strip(text):
        out = []
        for line in text.splitlines(True):
            if line.startswith("import "):
                continue
            if line.startswith("export default "):
                continue
            for prefix, replacement in PREFIXES:
                if line.startswith(prefix):
                    line = replacement + line[len(prefix):]
                    break
            out.append(line)
        return "".join(out)


    def read_package(path):
        files = {}
        for name in MEMBERS:
            full = os.path.join(path, name)
            require(os.path.isfile(full) and not os.path.islink(full), "缺少文件：" + name)
            require(os.path.getsize(full) <= MAX_BYTES, "文件过大：" + name)
            with open(full, encoding="utf-8") as handle:
                files[name] = handle.read(MAX_BYTES + 1)
        return files


    def read_tgz(path):
        files = {}
        with tarfile.open(path, "r:gz") as archive:
            members = archive.getmembers()
            require(len(members) <= 512, "压缩包成员过多")
            wanted = {"package/" + name for name in MEMBERS}
            for member in members:
                parts = PurePosixPath(member.name).parts
                require(parts and not member.name.startswith("/") and ".." not in parts
                        and "\\" not in member.name, "压缩包包含越界路径：" + member.name)
                if member.isdir():
                    continue
                require(member.isfile(), "压缩包包含非普通文件：" + member.name)
                require(member.size <= MAX_BYTES, "压缩包成员过大：" + member.name)
                if member.name not in wanted:
                    continue
                handle = archive.extractfile(member)
                require(handle is not None, "无法读取：" + member.name)
                files[member.name[len("package/"):]] = handle.read(MAX_BYTES + 1).decode("utf-8")
        return files


    def main():
        parser = argparse.ArgumentParser(description="把 frida-objc-bridge 拍平成单文件；输出已存在时拒绝覆盖")
        source = parser.add_mutually_exclusive_group(required=True)
        source.add_argument("--tgz", help="npm 下载的 .tgz")
        source.add_argument("--package", help="已解开的 package 目录")
        parser.add_argument("--out", required=True, help="写出的 .js；不能已存在")
        args = parser.parse_args()
        require(not os.path.lexists(args.out), "输出文件已存在；换一个名字或先确认旧文件")
        files = read_tgz(args.tgz) if args.tgz else read_package(args.package)
        for name in MEMBERS:
            require(name in files, "缺少文件：" + name)
        text = (strip(files["lib/api.js"]) + "\n" + strip(files["lib/fastpaths.js"])
                + "\n" + strip(files["index.js"]))
        for line in text.splitlines():
            require(not line.startswith("import ") and not line.startswith("export "),
                    "仍有顶层 import／export：" + line[:40])
        with open(args.out, "w", encoding="utf-8") as handle:
            handle.write(text)
        print("已写出 %s（%d 字节）" % (args.out, len(text.encode("utf-8"))))


    if __name__ == "__main__":
        try:
            main()
        except (ValueError, OSError, tarfile.TarError, UnicodeDecodeError) as error:
            raise SystemExit("拍平失败：" + str(error))
    """#
}
