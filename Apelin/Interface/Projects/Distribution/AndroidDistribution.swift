import ApelinCore
import ApelinProtocol
import UIKit

/// 两个入口共用设备选择和安装流程。只安装用户选中的已验证产物。
@MainActor
enum AndroidDistribution {
    static func install(artifactID: String, digest: String, from page: UIViewController, busy: @escaping @MainActor (Bool) -> Void) {
        busy(true)
        Task { [weak page] in
            defer { busy(false) }
            do {
                let response = try await ApelinService.app.androidDevices()
                guard let page, page.viewIfLoaded?.window != nil, page.presentedViewController == nil else { return }
                let devices = response.devices.filter { $0.state == "device" }
                guard !devices.isEmpty else {
                    let alert = UIAlertController(
                        title: String(localized: "No Android Device Connected"),
                        message: String(localized: "Connect a device over Wireless ADB in Settings ▸ Environment ▸ Android first."),
                        preferredStyle: .alert,
                    )
                    alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
                    alert.addAction(UIAlertAction(title: String(localized: "Open Android Settings"), style: .default) { [weak page] _ in
                        page?.navigationController?.pushViewController(AndroidEnvironmentController(), animated: true)
                    })
                    page.present(alert, animated: true)
                    return
                }
                let picker = UIAlertController(title: String(localized: "Choose an Android Device"), message: nil, preferredStyle: .alert)
                for device in devices {
                    let label = device.model.map { "\($0) (\(device.serial))" } ?? device.serial
                    picker.addAction(UIAlertAction(title: label, style: .default) { [weak page] _ in
                        guard let page else { return }
                        run(artifactID: artifactID, digest: digest, serial: device.serial, from: page, busy: busy)
                    })
                }
                picker.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
                page.present(picker, animated: true)
            } catch {
                page?.presentNotice(title: "Wireless ADB Install Failed", message: error.readableMessage)
            }
        }
    }

    private static func run(artifactID: String, digest: String, serial: String, from page: UIViewController, busy: @escaping @MainActor (Bool) -> Void) {
        busy(true)
        Task { [weak page] in
            defer { busy(false) }
            do {
                let path = try await Task.detached {
                    try DistributionPackages.verifiedAPK(id: artifactID, digest: digest).path
                }.value
                let result = try await ApelinService.app.androidInstallAPK(serial: serial, apkPath: path)
                let message = [result.serial, result.output].joined(separator: "\n")
                page?.presentNotice(title: "Installed on Android", message: message)
            } catch {
                page?.presentNotice(title: "Wireless ADB Install Failed", message: error.readableMessage)
            }
        }
    }
}
