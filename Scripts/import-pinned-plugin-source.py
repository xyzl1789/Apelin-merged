#!/usr/bin/env python3
"""从固定提交接入原版插件源码；只做逐项列出的项目命名适配，不触及用户数据。"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

PIN = "93341227eb0d54e5e2cbc53bfe93135f73f8d5f5"
ROOT = Path(__file__).resolve().parents[1]
FILES = {
    "Luros/Plugins/Runtime/PluginHostClient.swift": "Apelin/Plugins/Runtime/PluginHostClient.swift",
    "Luros/Plugins/Runtime/PluginHostServer.swift": "Apelin/Plugins/Runtime/PluginHostServer.swift",
    "Luros/Plugins/Runtime/PluginJSContext.swift": "Apelin/Plugins/Runtime/PluginJSContext.swift",
    "Luros/Plugins/Runtime/PluginRuntimeEngine.swift": "Apelin/Plugins/Runtime/PluginRuntimeEngine.swift",
    "Luros/Plugins/Runtime/PluginStore.swift": "Apelin/Plugins/Runtime/PluginStore.swift",
    "Luros/Plugins/Runtime/PluginZipArchive.swift": "Apelin/Plugins/Runtime/PluginZipArchive.swift",
    "Luros/Plugins/Runtime/PluginAppExecutorClient.swift": "Apelin/Plugins/Runtime/PluginAppExecutorClient.swift",
    "Luros/Plugins/Runtime/PluginNativeBridge.swift": "Apelin/Plugins/Runtime/PluginNativeBridge.swift",
    "Luros/Plugins/Native/PluginNativeExceptionGuard.h": "Apelin/Plugins/Native/PluginNativeExceptionGuard.h",
    "Luros/Plugins/Native/PluginNativeExceptionGuard.m": "Apelin/Plugins/Native/PluginNativeExceptionGuard.m",
    "Luros/Plugins/Native/PluginNativeExecutor.swift": "Apelin/Plugins/Native/PluginNativeExecutor.swift",
    "Luros/Plugins/Native/PluginNativeSwizzle.swift": "Apelin/Plugins/Native/PluginNativeSwizzle.swift",
    "Luros/Plugins/Native/PluginNativeValues.swift": "Apelin/Plugins/Native/PluginNativeValues.swift",
    "Luros/Interface/Plugins/PluginGlobalUIEngine.swift": "Apelin/Interface/Plugins/LurosPluginGlobalUIEngine.swift",
    "Luros/Interface/Plugins/PluginUISlotManager.swift": "Apelin/Interface/Plugins/LurosPluginUISlotManager.swift",
    "Luros/Interface/Plugins/PluginWebPanelController.swift": "Apelin/Interface/Plugins/LurosPluginWebPanelController.swift",
    "Luros/Interface/Settings/Plugins/PluginsController.swift": "Apelin/Interface/Settings/Plugins/PluginsController.swift",
    "Packages/LurosKit/Sources/LurosProtocol/Operations/Plugins.swift": "Packages/ApelinKit/Sources/ApelinProtocol/Operations/Plugins.swift",
    "Lurosd/Session/Plugin/PluginHostSupervisor.swift": "Apelind/Session/Plugin/PluginHostSupervisor.swift",
    "Lurosd/Dispatch/PluginsHandler.swift": "Apelind/Dispatch/PluginsHandler.swift",
}
TOKENS = {
    "LurosCore": "ApelinCore", "LurosProtocol": "ApelinProtocol",
    "LurosService": "ApelinService", "LurosError": "ApelinError",
    "lurosPluginsDidChange": "apelinPluginsDidChange",
    "lurosPluginUISlotsDidChange": "apelinPluginUISlotsDidChange",
    "lurosOpenCreatorPrompt": "apelinOpenPluginCreatorPrompt",
}


def replace_once(text, before, after, label):
    count = text.count(before)
    if count != 1:
        raise ValueError(f"预期一次性适配 {label}，实际匹配 {count} 次")
    return text.replace(before, after, 1)


def apply_integration_adaptations(text, upstream):
    # 宿主角色与 reverse bridge 必须先于 activate 注册，启动脚本才不会在子进程误投通知。
    if upstream == "Luros/Plugins/Runtime/PluginHostServer.swift":
        text = replace_once(
            text,
            "        engine.startIfNeeded()\n        engine.isStandaloneHost = true\n        engine.nativeBridge = nativeBridge\n        nativeBridge.onEvent = { [weak engine] pluginID, subID, payload in\n            engine?.notifyNativeEvent(pluginID: pluginID, subID: subID, payload: payload)\n        }\n",
            "        engine.isStandaloneHost = true\n        engine.nativeBridge = nativeBridge\n        nativeBridge.onEvent = { [weak engine] pluginID, subID, payload in\n            engine?.notifyNativeEvent(pluginID: pluginID, subID: subID, payload: payload)\n        }\n        nativeBridge.onAttach = { [weak engine] in\n            guard let engine else { return }\n            Task.detached { await engine.flushPendingAgentTriggers() }\n        }\n        engine.startIfNeeded()\n",
            "PluginHostServer 启动顺序",
        )
        text = replace_once(
            text,
            "            if let ack = try? JSONEncoder().encode(PluginRPCResponse(id: req.id, result: .object([\"ok\": .bool(true)]))) {\n                Self.writeFrame(fd: fd, payload: ack)\n            }\n",
            "            if let ack = try? JSONEncoder().encode(PluginRPCResponse(id: req.id, result: .object([\"ok\": .bool(true)]))),\n               Self.writeFrame(fd: fd, payload: ack)\n            {\n                nativeBridge.notifyAppExecutorReady()\n            }\n",
            "PluginHostServer app executor 握手顺序",
        )
    if upstream == "Luros/Plugins/Runtime/PluginNativeBridge.swift":
        text = replace_once(
            text,
            "    var onEvent: ((String, String, JSONValue) -> Void)?\n",
            "    var onEvent: ((String, String, JSONValue) -> Void)?\n    var onAttach: (() -> Void)?\n",
            "PluginNativeBridge attach 回调属性",
        )
        text = replace_once(
            text,
            "        let start = !reading\n        reading = true\n        lock.unlock()\n        guard start else { return }\n        Thread.detachNewThread { [weak self] in self?.readLoop() }\n    }\n\n    @objc dynamic func detach() {\n",
            "        let start = !reading\n        reading = true\n        lock.unlock()\n        guard start else { return }\n        Thread.detachNewThread { [weak self] in self?.readLoop() }\n    }\n\n    func notifyAppExecutorReady() {\n        let attached = onAttach\n        attached?()\n    }\n\n    @objc dynamic func detach() {\n",
            "PluginNativeBridge ACK 后 attach 回调",
        )
    if upstream == "Luros/Plugins/Runtime/PluginRuntimeEngine.swift":
        text = replace_once(
            text,
            "    private var latestPresent: PluginUIPresentDirective?\n    private var uiEventObservers: [UUID: @Sendable (String, String, JSONValue) -> Void] = [:]\n",
            "    private var latestPresent: PluginUIPresentDirective?\n    private var pendingAgentTriggers: [PluginAgentTriggerRequest] = []\n    private var agentTriggerFlushRunning = false\n    private var uiEventObservers: [UUID: @Sendable (String, String, JSONValue) -> Void] = [:]\n",
            "PluginRuntimeEngine trigger 队列状态",
        )
    # triggerAgent 只经固定 app-executor socket 回到主应用，不直接以插件宿主身份调用 agent XPC。
    old_trigger = '''    private func triggerAgent(projectID: String?, prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task.detached {
            do {
                let targetProject = projectID ?? "__general__"
                let opened = try await ApelinService.app.agentOpen(
                    AgentOpenRequest(projectID: targetProject)
                )
                try await ApelinService.app.agentPrompt(
                    sessionID: opened.sessionID,
                    text: trimmed
                )
            } catch {
                NSLog("Luros plugin triggerAgent failed: %@", String(describing: error))
            }
        }
    }
'''
    new_trigger = '''    private func triggerAgent(projectID: String?, prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let request = PluginAgentTriggerRequest(projectID: projectID ?? "__general__", prompt: trimmed)
        if isStandaloneHost {
            guard let bridge = nativeBridge else {
                NSLog("Luros plugin triggerAgent failed: app executor is unavailable")
                return
            }
            Task.detached {
                do {
                    for _ in 0 ..< 20 {
                        if bridge.isAttached {
                            _ = try await bridge.call(
                                method: "agent.trigger",
                                params: .object([
                                    "projectID": .string(request.projectID),
                                    "prompt": .string(request.prompt),
                                ])
                            )
                            return
                        }
                        try await Task.sleep(nanoseconds: 250_000_000)
                    }
                    throw ApelinError(.unavailable, "App executor did not connect")
                } catch {
                    NSLog("Luros plugin triggerAgent failed: %@", String(describing: error))
                }
            }
        } else {
            DispatchQueue.main.async {
                guard PluginAgentTriggerInbox.shared.submit(request) else {
                    NSLog("Luros plugin triggerAgent failed: app request queue is full")
                    return
                }
            }
        }
    }
'''
    if upstream == "Luros/Plugins/Runtime/PluginRuntimeEngine.swift":
        text = replace_once(text, old_trigger, new_trigger, "PluginRuntimeEngine triggerAgent")
        queued_trigger = '''    private func triggerAgent(projectID: String?, prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let request = PluginAgentTriggerRequest(projectID: projectID ?? "__general__", prompt: trimmed)
        if isStandaloneHost {
            lock.lock()
            guard pendingAgentTriggers.count < 64 else {
                lock.unlock()
                NSLog("Luros plugin triggerAgent failed: host request queue is full")
                return
            }
            pendingAgentTriggers.append(request)
            let shouldFlush = !agentTriggerFlushRunning && nativeBridge?.isAttached == true
            lock.unlock()
            if shouldFlush {
                Task.detached { [weak self] in await self?.flushPendingAgentTriggers() }
            }
        } else {
            DispatchQueue.main.async {
                guard PluginAgentTriggerInbox.shared.submit(request) else {
                    NSLog("Luros plugin triggerAgent failed: app request queue is full")
                    return
                }
            }
        }
    }

    func flushPendingAgentTriggers() async {
        lock.lock()
        guard !agentTriggerFlushRunning else { lock.unlock(); return }
        agentTriggerFlushRunning = true
        lock.unlock()

        while true {
            lock.lock()
            guard let request = pendingAgentTriggers.first, let bridge = nativeBridge else {
                agentTriggerFlushRunning = false
                lock.unlock()
                return
            }
            guard bridge.isAttached else {
                agentTriggerFlushRunning = false
                lock.unlock()
                return
            }
            lock.unlock()

            do {
                let result = try await bridge.call(
                    method: "agent.trigger",
                    params: .object([
                        "projectID": .string(request.projectID),
                        "prompt": .string(request.prompt),
                    ])
                )
                guard result.objectValue?["accepted"]?.boolValue == true else {
                    throw ApelinError(.unavailable, "App executor did not accept agent trigger")
                }
                lock.lock()
                if pendingAgentTriggers.first?.id == request.id {
                    pendingAgentTriggers.removeFirst()
                }
                lock.unlock()
            } catch {
                let stillAttached = bridge.isAttached
                lock.lock()
                if stillAttached, pendingAgentTriggers.first?.id == request.id {
                    // 回应超时但连接仍存活时结果未知；丢弃而不重放，避免重复发送。
                    pendingAgentTriggers.removeFirst()
                }
                agentTriggerFlushRunning = false
                lock.unlock()
                NSLog("Luros plugin triggerAgent failed: %@", String(describing: error))
                return
            }
        }
    }
'''
        text = replace_once(text, new_trigger, queued_trigger, "PluginRuntimeEngine trigger 队列")
    # Swift extension 不能声明静态存储属性；用私有状态类型维持只安装一次语义。
    old_hook = '''private extension UIViewController {
    private static var didInstallPluginGlobalHooks = false

    static func installPluginGlobalLifecycleHooks() {
        guard !didInstallPluginGlobalHooks else { return }
        didInstallPluginGlobalHooks = true
'''
    new_hook = '''private enum PluginGlobalLifecycleHookState {
    static var didInstall = false
}

private extension UIViewController {
    static func installPluginGlobalLifecycleHooks() {
        guard !PluginGlobalLifecycleHookState.didInstall else { return }
        PluginGlobalLifecycleHookState.didInstall = true
'''
    if upstream == "Luros/Interface/Plugins/PluginGlobalUIEngine.swift":
        text = replace_once(text, old_hook, new_hook, "PluginGlobalUIEngine hook 状态")
    # app-executor 反向桥接收 triggerAgent；应用再把它交给聊天运行时。
    trigger_types = '''import UIKit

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

/// App-side persistent reverse-channel client.'''
    if upstream == "Luros/Plugins/Runtime/PluginAppExecutorClient.swift":
        text = replace_once(text, "import UIKit\n\n/// App-side persistent reverse-channel client.", trigger_types, "PluginAppExecutorClient 请求收件箱")
    old_reader = '''            } else if method == PluginNativeRPC.requestGrant {
                let pluginID = params["pluginID"]?.stringValue ?? ""
                Task { @MainActor in
                    let granted = await PluginNativeGrantPrompt.request(pluginID: pluginID)
                    self.reply(fd, PluginRPCResponse(id: id, result: .object(["granted": .bool(granted)])))
                }
            }
'''
    new_reader = '''            } else if method == PluginNativeRPC.requestGrant {
                let pluginID = params["pluginID"]?.stringValue ?? ""
                Task { @MainActor in
                    let granted = await PluginNativeGrantPrompt.request(pluginID: pluginID)
                    self.reply(fd, PluginRPCResponse(id: id, result: .object(["granted": .bool(granted)])))
                }
            } else if method == "agent.trigger" {
                guard let projectID = params["projectID"]?.stringValue,
                      (1 ... 128).contains(projectID.utf8.count),
                      let prompt = params["prompt"]?.stringValue,
                      !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      prompt.utf8.count <= 32 * 1024
                else {
                    self.reply(fd, PluginRPCResponse(id: id, error: "Invalid agent trigger"))
                    continue
                }
                let request = PluginAgentTriggerRequest(projectID: projectID, prompt: prompt)
                Task { @MainActor in
                    let accepted = PluginAgentTriggerInbox.shared.submit(request)
                    let response: PluginRPCResponse = accepted
                        ? PluginRPCResponse(id: id, result: .object(["accepted": .bool(true)]))
                        : PluginRPCResponse(id: id, error: "Agent trigger queue is full")
                    self.reply(fd, response)
                }
            }
'''
    if upstream == "Luros/Plugins/Runtime/PluginAppExecutorClient.swift":
        text = replace_once(text, old_reader, new_reader, "PluginAppExecutorClient agent.trigger RPC")
    return text


def source(path):
    return subprocess.check_output(["git", "show", PIN + ":" + path], cwd=ROOT)


def adapted(data, upstream, *, include_executor_patches=True, include_selected_patches=True):
    text = data.decode("utf-8")
    for before, after in TOKENS.items():
        text = re.sub(r"\b" + re.escape(before) + r"\b", after, text)
    # 仅进程资源命名隔离；默认官方商店 URL 与所有可见原文保持不变。
    text = text.replace("com.fluoxetine.luros.plugins", "com.xyzl.apelin.plugins")
    text = text.replace("/tmp/com.fluoxetine.luros.", "/tmp/com.xyzl.apelin.plugins.")
    text = text.replace('UserDefaults(suiteName: "com.fluoxetine.luros")', 'UserDefaults(suiteName: "wiki.qaq.apelin")')
    text = text.replace("/Applications/Luros.app/Luros", "/Applications/Apelin.app/Apelin")
    text = text.replace('"LUROS_PREFIX=', '"APELIN_PREFIX=')
    text = apply_integration_adaptations(text, upstream)
    # 本应用仍保留旧人工审核服务的同名本地类型；导入新运行时必须明确引用协议模型。
    if upstream in ("Luros/Plugins/Runtime/PluginStore.swift", "Luros/Interface/Settings/Plugins/PluginsController.swift"):
        text = re.sub(r"\b(PluginCatalogSource|PluginCatalogEntry|PluginSettingDescriptor|PluginSettingOption)\b",
                      r"ApelinProtocol.\1", text)
    # 新版 JS 插件与旧 APPluginStore 的人工授权目录严格分离；不迁移 authorization.json。
    if upstream == "Packages/LurosKit/Sources/LurosProtocol/Operations/Plugins.swift":
        text = replace_once(text, 'public static let directoryName = "Plugins"',
                            'public static let directoryName = "JSPlugins"',
                            "JS 插件独立存储目录")
    if upstream == "Luros/Plugins/Runtime/PluginStore.swift":
        text = replace_once(text, "under `<DataRoot>/Plugins/`.",
                            "under `<DataRoot>/JSPlugins/`.",
                            "PluginStore 独立目录说明")
    # 新增诊断日志统一使用简体中文；固定上游的可见 UI 文案不在这里改写。
    text = text.replace('NSLog("Luros --plugin-host: another instance already holds %@", lockPath)',
                        'NSLog("插件宿主：已有实例占用 %@", lockPath)')
    text = text.replace('NSLog("Luros --plugin-host: failed to bind %@", socketPath)',
                        'NSLog("插件宿主：无法绑定 %@", socketPath)')
    text = text.replace('NSLog("Luros --plugin-host: listening on %@ (pid=%d)", socketPath, getpid())',
                        'NSLog("插件宿主：正在监听 %@（进程 %d）", socketPath, getpid())')
    text = text.replace('NSLog("Luros plugin triggerAgent failed: app executor is unavailable")',
                        'NSLog("插件 triggerAgent 失败：应用执行器不可用")')
    text = text.replace('NSLog("Luros plugin triggerAgent failed: host request queue is full")',
                        'NSLog("插件 triggerAgent 失败：宿主请求队列已满")')
    text = text.replace('NSLog("Luros plugin triggerAgent failed: app request queue is full")',
                        'NSLog("插件 triggerAgent 失败：应用请求队列已满")')
    text = text.replace('NSLog("Luros plugin triggerAgent failed: %@", String(describing: error))',
                        'NSLog("插件 triggerAgent 失败：%@", String(describing: error))')
    text = text.replace('NSLog("Luros: set aside unreadable plugin state: %@", String(describing: error))',
                        'NSLog("插件状态无法读取，已保留原文件：%@", String(describing: error))')
    # 宿主桥的接线补丁逐段精确匹配；固定上游变化时立即失败，不默默覆盖工作树。
    patch_files = [ROOT / "Scripts/plugin-agent-host-patches.json"]
    if include_executor_patches:
        patch_files.append(ROOT / "Scripts/plugin-executor-connection-patches.json")
    for patch_file in patch_files:
        patches = json.loads(patch_file.read_text(encoding="utf-8"))
        for index, patch in enumerate(patches.get(FILES[upstream], [])):
            text = replace_once(text, patch["before"], patch["after"], f"宿主接线 {patch_file.name} {upstream} #{index + 1}")
    # 只改Swift内部类型标识，不合并旧Plugins实例、授权或HTML来源。
    ui_types = (
        "PluginGlobalUIEngine", "PluginUISlotManager", "PluginWebPanelController",
        "PluginDetailController", "PluginLogsController", "PluginSourcesController", "PluginOverlayHostView",
    )
    for name in ui_types:
        text = re.sub(r"\b" + name + r"\b", "Luros" + name, text)
    if upstream == "Luros/Interface/Plugins/PluginGlobalUIEngine.swift":
        text = replace_once(text,
                            '            return String(full[full.index(after: dot)...])\n        }\n        return full\n    }\n\n    static func isAppScreen',
                            '            return canonicalScreenName(String(full[full.index(after: dot)...]))\n        }\n        return canonicalScreenName(full)\n    }\n\n    private static func canonicalScreenName(_ name: String) -> String {\n        switch name {\n        case "LurosPluginWebPanelController": return "PluginWebPanelController"\n        case "LurosPluginDetailController": return "PluginDetailController"\n        case "LurosPluginLogsController": return "PluginLogsController"\n        case "LurosPluginSourcesController": return "PluginSourcesController"\n        default: return name\n        }\n    }\n\n    static func isAppScreen',
                            "保持原插件API中的页面名")
        text = replace_once(text,
                            "        tableView.tableFooterView = panel\n    }\n\n    private func captureOriginalState",
                            "        if !APPluginTableFooter.setLuros(panel, in: tableView) {\n            tableView.tableFooterView = panel\n        }\n    }\n\n    private func captureOriginalState",
                            "设置页新旧页脚组合")
        text = replace_once(text,
                            "        for (table, state) in pairs {\n            if table.tableFooterView is PluginTableFooterPanelView {",
                            "        for (table, state) in pairs {\n            if APPluginTableFooter.clearLuros(in: table) { continue }\n            if table.tableFooterView is PluginTableFooterPanelView {",
                            "仅移除新版自有页脚")
    if include_selected_patches:
        selected = json.loads((ROOT / "Scripts/plugin-112-selected-patches.json").read_text(encoding="utf-8"))
        if selected["referenceCommit"] != "e62b0ca0fa0f0218a76eb42eef7b42d19dfba958":
            raise ValueError("选定新版来源不匹配")
        for index, patch in enumerate(selected["files"].get(FILES[upstream], [])):
            text = replace_once(text, patch["before"], patch["after"], f"选定新版 {upstream} #{index + 1}")
    return text.encode("utf-8")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def record_executor_patches():
    """仅记录本轮已审阅的六个源文件，不改写导入源码或用户数据。"""
    import difflib
    allowed = {
        "Apelin/Plugins/Runtime/PluginHostServer.swift",
        "Apelin/Plugins/Runtime/PluginJSContext.swift",
        "Apelin/Plugins/Runtime/PluginRuntimeEngine.swift",
        "Apelin/Plugins/Runtime/PluginAppExecutorClient.swift",
        "Apelin/Plugins/Runtime/PluginNativeBridge.swift",
        "Apelin/Plugins/Native/PluginNativeExecutor.swift",
    }
    patches = {}
    for upstream, destination in FILES.items():
        before = adapted(source(upstream), upstream, include_executor_patches=False).decode("utf-8")
        after = (ROOT / destination).read_text(encoding="utf-8")
        if before == after:
            continue
        if destination not in allowed:
            raise ValueError(f"记录范围外的同源文件存在变化，停止：{destination}")
        original = before.splitlines(keepends=True)
        current = after.splitlines(keepends=True)
        changes = []
        for group in difflib.SequenceMatcher(None, original, current, autojunk=False).get_grouped_opcodes(3):
            first, last = group[0], group[-1]
            old = "".join(original[first[1]:last[2]])
            new = "".join(current[first[3]:last[4]])
            before = replace_once(before, old, new, f"连接补丁 {destination}")
            changes.append({"before": old, "after": new})
        if before != after:
            raise ValueError(f"补丁未能精确还原文件：{destination}")
        patches[destination] = changes
    path = ROOT / "Scripts/plugin-executor-connection-patches.json"
    path.write_text(json.dumps(patches, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"已记录连接适配：{len(patches)} 个文件，{sum(map(len, patches.values()))} 段；未改写任何源码。")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--write", action="store_true")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--record-executor-patches", action="store_true", help="只记录当前六个连接源文件的精确补丁与摘要")
    args = parser.parse_args()
    if args.record_executor_patches:
        if args.write:
            parser.error("记录补丁不能同时覆盖源码")
        record_executor_patches()
    entries = []
    failed = False
    for upstream, destination in FILES.items():
        raw = source(upstream)
        expected = adapted(raw, upstream)
        path = ROOT / destination
        old = path.read_bytes() if path.exists() else None
        if args.write:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(expected)
        equal = path.exists() and path.read_bytes() == expected
        entries.append({"source": upstream, "destination": destination,
                        "sourceSHA256": digest(raw), "adaptedSHA256": digest(expected),
                        "matchesAdaptedUpstream": equal})
        print(("一致" if equal else "待接入") + " " + destination)
        failed |= not equal
    if args.write or args.record_executor_patches:
        manifest = ROOT / "Documents/Research/Plugin-Pinned-Source-Map.json"
        manifest.write_text(json.dumps({"commit": PIN, "files": entries}, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    if args.check and failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
