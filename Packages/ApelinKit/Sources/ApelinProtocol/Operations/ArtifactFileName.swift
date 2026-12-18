import Foundation

/// 构建产物交给用户时叫什么，只在这里生成一次：打包器写出的文件名、
/// 对话里的交付卡片、分享面板和安装记录读的都是这同一个名字，所以不同项目
/// 的插件包看起来一致，也能一眼看出该装哪一个。
///
/// 形如 `<插件名>_<版本>_<越狱环境>-<架构>.deb`，例如
/// `抖音增强_1.0.1_roothide-iphoneos-arm64e.deb`。
public enum ArtifactFileName {
    /// 插件名部分最多这么多个字符，名字太长会把版本和环境挤出屏幕。
    public static let maximumStemLength = 40

    /// 包文件的扩展名；只有 `.deb` 走这套统一命名，`.ipa` 与 `.apk` 各有自己的产物。
    public static let debExtension = "deb"

    /// 一次构建交付的文件名。
    ///
    /// - Parameters:
    ///   - name: 插件名，取包的显示名；为空或全是不能进文件名的字符时用包 ID 的末段。
    ///   - packageID: 包的标识符，插件名为空时用它兜底。
    ///   - version: 这一次构建生效的包版本，可能带 epoch（`1:` 会被写成 `%3a`）。
    ///   - bootstrap: `roothide` 或 `rootless`。
    ///   - architecture: 包的架构（`iphoneos-arm64e`）。
    public static func make(
        name: String?,
        packageID: String,
        version: String,
        bootstrap: String,
        architecture: String
    ) -> String {
        let stem = shortName(name) ?? shortName(packageID).flatMap { id in
            // 包 ID 的末段比整串更像插件名：com.example.dockflip → dockflip
            (id as NSString).pathExtension.isEmpty ? id : (id as NSString).lastPathComponent
        } ?? "package"
        var parts = [stem]
        if let version = safeVersion(version), !version.isEmpty {
            parts.append(version)
        }
        let target = [bootstrap, architecture].filter { !$0.isEmpty }.joined(separator: "-")
        if !target.isEmpty {
            parts.append(target)
        }
        return parts.joined(separator: "_") + "." + debExtension
    }

    /// 插件名里能进文件名的字符：字母、数字、汉字与 `._+-`；空白变 `-`，
    /// 别的符号丢掉，连着的一串 `-` 合成一个，首尾的 `-.` 去掉。全被丢光时为 nil。
    static func shortName(_ name: String?) -> String? {
        guard let name else { return nil }
        var out = ""
        var pendingDash = false
        for character in name.trimmingCharacters(in: .whitespacesAndNewlines) {
            if character.isLetter || character.isNumber || "-_+.".contains(character) {
                if pendingDash, !out.isEmpty, out.last != "-" {
                    out.append("-")
                }
                pendingDash = false
                out.append(character)
            } else if character.isWhitespace {
                pendingDash = true
            }
            if out.count >= maximumStemLength { break }
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        guard !trimmed.isEmpty else { return nil }
        var collapsed = trimmed
        while collapsed.contains("--") {
            collapsed = collapsed.replacingOccurrences(of: "--", with: "-")
        }
        return String(collapsed.prefix(maximumStemLength))
    }

    /// 版本里能进文件名的字符：`0-9 A-Z a-z . + ~ -`；Debian 的 epoch 冒号
    /// 在文件名里是 `%3a`，与 dpkg-name 一致。一个字符都不剩时为 nil。
    static func safeVersion(_ version: String) -> String? {
        let allowed = Set("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz.+~-")
        var out = ""
        for character in version.trimmingCharacters(in: .whitespacesAndNewlines) {
            if character == ":" {
                out += "%3a"
            } else if allowed.contains(character) {
                out.append(character)
            }
        }
        guard !out.isEmpty, !out.hasPrefix(".") else { return nil }
        return out
    }
}