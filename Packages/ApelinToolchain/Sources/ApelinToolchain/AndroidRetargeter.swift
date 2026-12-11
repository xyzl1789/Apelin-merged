import Darwin
import Foundation

/// 将 Android 工具包中的 arm64 Mach-O 重定位到 iOS 16，并用现有签名器重新签名。
public enum AndroidMachORetargeter {
    public struct Summary: Sendable, Equatable {
        public var patchedFiles: [String]
        public var skippedNonARM64: [String]
        public init(patchedFiles: [String] = [], skippedNonARM64: [String] = []) {
            self.patchedFiles = patchedFiles
            self.skippedNonARM64 = skippedNonARM64
        }
    }

    @discardableResult
    public static func retargetFile(
        at url: URL,
        minimumOS: UInt32 = 0x0010_0000,
        identifier: String? = nil,
        dynamicCodesigning: Bool = true
    ) throws -> Bool {
        guard let data = try? Data(contentsOf: url), data.count >= 4 else { return false }
        let magic = data.withUnsafeBytes { $0.load(as: UInt32.self) }
        guard magic == 0xFEED_FACF || magic == 0xBEBA_FECA else { return false }
        var image: MachOImage
        do {
            image = try MachOImage(data)
        } catch {
            return false
        }
        // Normalize macOS framework version paths before rewriting Mach-O load commands.
        try image.retarget(minimumOS: minimumOS) { name, _ in MachOImage.flattened(name) }
        let name = identifier ?? "com.xyzl.android.\(url.lastPathComponent)"
        let signed = try image.signed(identifier: name, forSelfTest: true, dynamicCodesigning: dynamicCodesigning)
        let permissions = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o755
        try signed.write(to: url, options: .atomic)
        chmod(url.path, mode_t(permissions | 0o755))
        return true
    }

    public static func retargetTree(under directory: URL, dynamicCodesigning: Bool = true) throws -> Summary {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey],
            options: [.skipsPackageDescendants]
        ) else { return Summary() }
        var summary = Summary()
        let root = directory.standardizedFileURL.path
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            guard values?.isSymbolicLink != true, values?.isRegularFile == true else { continue }
            let relative = file.path.hasPrefix(root + "/") ? String(file.path.dropFirst(root.count + 1)) : file.lastPathComponent
            if relative.hasPrefix("sysroot/") || relative.contains("/sysroot/") { continue }
            if try retargetFile(at: file, dynamicCodesigning: dynamicCodesigning) {
                summary.patchedFiles.append(relative)
            } else if let head = try? Data(contentsOf: file), head.count >= 4 {
                let magic = head.withUnsafeBytes { $0.load(as: UInt32.self) }
                if magic == 0xFEED_FACF || magic == 0xBEBA_FECA { summary.skippedNonARM64.append(relative) }
            }
        }
        return summary
    }
}
