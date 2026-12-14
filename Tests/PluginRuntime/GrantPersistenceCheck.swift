import ApelinCore
import ApelinProtocol
import Foundation

extension DataFolder {
    static var app: DataFolder { fatalError("必须注入独立目录") }
}

/// 编译生产 PluginStore。仅将磁盘提交点替换成无通知的临时目录写入或确定性失败。
@main
enum PluginGrantPersistenceCheck {
    enum Failure: Error { case simulatedWrite }

    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("grant-\(UUID().uuidString)", isDirectory: true)
        let id = "fixture.sample"
        let store = PluginStore(root: root) { data, url, _ in
            try data.write(to: url, options: .atomic)
        }
        try store.setEnabled(true, for: id)
        let failing = PluginStore(root: root) { _, _, _ in throw Failure.simulatedWrite }
        failing.onNativeRestore = { _ in preconditionFailure("写失败不能发布恢复成功") }
        func reject(_ operation: () throws -> Void) throws {
            let before = try Data(contentsOf: store.stateURL)
            do {
                try operation()
                preconditionFailure("写错误必须抛出")
            } catch Failure.simulatedWrite {}
            let after = try Data(contentsOf: store.stateURL)
            precondition(before == after)
            _ = failing.readState() // 旧的漏解锁会阻塞，由外层超时终止。
        }
        try reject { try failing.setNativeGranted(true, pluginID: id) }
        precondition(!failing.nativeGranted(pluginID: id))
        try store.setNativeGranted(true, pluginID: id)
        precondition(failing.nativeGranted(pluginID: id))
        try reject { try failing.setNativeGranted(false, pluginID: id) }
        try reject { try failing.setNativeMasterEnabled(false) }
        try reject { try failing.setEnabled(false, for: id) }
        precondition(failing.nativeMasterEnabled && failing.nativeGranted(pluginID: id))
        var restored = [String?]()
        store.onNativeRestore = { [weak store] target in
            guard let store else { preconditionFailure("存储过早释放") }
            _ = store.readState()
            restored.append(target)
        }
        let manifest = PluginManifest(id: id, name: "测试插件")
        let folder = try store.pluginDirectory(id: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent("manifest.json"))
        let stale = PluginSummary(manifest: manifest, enabled: true, state: .running)
        let other = PluginSummary(manifest: PluginManifest(id: "other.sample", name: "其他插件"), enabled: true, state: .running)
        precondition(store.reconciledSummaries([stale, other]) == [stale])
        let missingHost = store.reconciledSummaries(nil, hostIssue: "宿主未就绪")
        precondition(missingHost.first?.state == .error && missingHost.first?.lastError == "宿主未就绪")
        let failed = PluginSummary(manifest: manifest, enabled: true, state: .error, lastError: "激活失败")
        precondition(store.reconciledSummaries([failed]) == [failed])
        try store.setEnabled(false, for: id)
        let disabled = PluginSummary(manifest: manifest, enabled: false, state: .disabled)
        precondition(store.reconciledSummaries(nil, hostIssue: "宿主未就绪") == [disabled])
        precondition(store.reconciledSummaries([other, disabled]) == [disabled])
        for reply in [[stale, other], [other], []] {
            let readback = store.reconciledSummaries(reply)
            precondition(readback.count == 1 && !readback[0].enabled && readback[0].state == .error)
        }
        precondition(store.reconciledSummaries(nil).first?.enabled == false)
        precondition(!store.nativeGranted(pluginID: id))
        try store.setNativeGranted(false, pluginID: id)
        precondition(store.readState().entry(for: id)?.nativeGrantRevision == nil)
        do {
            try store.setNativeGranted(true, pluginID: id)
            preconditionFailure("不能向已停用插件新增授权")
        } catch PluginStoreError.pluginNotFound(_) {}
        try store.setNativeMasterEnabled(false)
        precondition(!store.nativeMasterEnabled)
        try store.uninstall(id: id)
        do {
            try store.setNativeGranted(true, pluginID: id)
            preconditionFailure("旧授权回调不能重建插件")
        } catch PluginStoreError.pluginNotFound(_) {}
        precondition(store.readState().entry(for: id) == nil)
        precondition(restored == [id, id, nil, id])
        print("插件授权持久化回归通过，已覆盖失败回读、锁外恢复、停用和卸载。")
    }
}
