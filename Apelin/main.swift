import ApelinProtocol
import Darwin
import UIKit

// 子角色在任何主应用初始化之前分流。无效或尚未接入的角色不能误入 UIApplicationMain，
// 也不能清除主应用的场景恢复记录。后台恢复不经过这个冷启动入口。
switch AppProcessRole.resolve(arguments: CommandLine.arguments) {
case .application:
    ApelinControlDirectory.removeLegacyDirectories()
    #if !targetEnvironment(macCatalyst)
        do {
            if let bundleIdentifier = Bundle.main.bundleIdentifier {
                let library = try FileManager.default.url(
                    for: .libraryDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: false,
                )
                try SceneRestorationReset.removeSavedState(
                    in: library,
                    bundleIdentifier: bundleIdentifier,
                )
            }
        } catch {
            NSLog("无法清除已保存的场景状态：%@", String(describing: error))
        }
    #endif
    UIApplicationMain(
        CommandLine.argc,
        CommandLine.unsafeArgv,
        nil,
        NSStringFromClass(AppDelegate.self),
    )
case let .petHUD(interactive, instance):
    // 独立 HUD 返回前已关闭窗口及观察者，不退出一个正在前台运行的主应用。
    // 冷启动入口由系统主线程同步执行，不能异步等待尚未启动的 HUD 运行循环。
    MainActor.assumeIsolated {
        exit(PetHUDHost.run(interactive: interactive, instance: instance))
    }
case .pluginHost:
    // 使用固定上游的同一可执行文件宿主入口；角色鉴权仍禁止它成为主应用对端。
    PluginHostServer().runForever()
case .invalid:
    exit(EX_USAGE)
}
