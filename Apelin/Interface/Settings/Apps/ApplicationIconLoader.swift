import ApelinProtocol
import UIKit

/// Loads an installed application's icon for Settings ▸ Apps.
///
/// IconServices is not linked into the app target here, so the loader uses the
/// bundle's declared icon files as the stable fallback: it reads the plist and
/// then loads those files directly with `UIImage(contentsOfFile:)`. This also
/// works for apps whose bundle is outside the app's own container. A generic
/// symbol remains for stale registrations or bundles that expose no readable
/// icon file.
enum ApplicationIconLoader {
    private static let cache = NSCache<NSString, UIImage>()
    // Keep the fallback identical to Settings ▸ Apps' own leading glyph so
    // missing bundle icons do not introduce a different visual language.
    private static let placeholder = SettingsGlyph.apps.image ?? UIImage()

    static func image(for application: ApplicationSummary) -> UIImage {
        let key = (application.path ?? application.bundleID) as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let image = application.path.flatMap(loadBundleIcon(at:)) ?? placeholder
        cache.setObject(image, forKey: key)
        return image
    }

    private static func loadBundleIcon(at path: String) -> UIImage? {
        let infoURL = URL(fileURLWithPath: path, isDirectory: true)
            .appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: infoURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let values = plist as? [String: Any]
        else { return nil }

        var names: [String] = []
        func appendNames(_ value: Any?) {
            guard let values = value as? [String] else { return }
            for value in values where !value.isEmpty && !names.contains(value) {
                names.append(value)
            }
        }

        appendNames(values["CFBundleIconFiles"])
        if let icons = values["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any]
        {
            appendNames(primary["CFBundleIconFiles"])
        }
        if let iconName = values["CFBundleIconName"] as? String, !iconName.isEmpty {
            appendNames([iconName])
        }

        let bundleURL = URL(fileURLWithPath: path, isDirectory: true)
        for name in names {
            // Icon file names are bundle-local. Do not let a malformed plist
            // turn an icon lookup into a path outside the application bundle.
            guard !name.contains("/") && name != "." && name != ".." else { continue }
            let ext = (name as NSString).pathExtension
            let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
            let suffixes = ["@3x", "@2x", ""]
            let extensions = ext.isEmpty ? ["png", "jpg", "jpeg"] : [ext]
            for suffix in suffixes {
                for extensionName in extensions {
                    let filename = stem + suffix + "." + extensionName
                    let url = bundleURL.appendingPathComponent(filename)
                    if let image = UIImage(contentsOfFile: url.path) {
                        return image
                    }
                }
            }
        }
        return nil
    }
}
