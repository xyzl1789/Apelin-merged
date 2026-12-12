import Foundation

/// 经过审查的 Android 开发组件目录。组件树只写入用户数据目录，安装时再对其中的 arm64 Mach-O 做 iOS 重定位。
public enum AndroidCatalog {
    public enum ArchiveKind: String, Codable, Sendable {
        case zip
        case tarArchive
        case debPair
        case selectiveNDKZip
    }

    public struct Release: Sendable, Equatable {
        public let id: String
        public let kind: String
        public let displayName: String
        public let version: String
        public let requiredForBase: Bool
        public let archiveKind: ArchiveKind
        public let urls: [String]
        public let relativeDestination: String
        public let downloadBytes: Int64
        public let needsMachORetarget: Bool
        public let notes: String?

        public init(
            id: String,
            kind: String,
            displayName: String,
            version: String,
            requiredForBase: Bool,
            archiveKind: ArchiveKind,
            urls: [String],
            relativeDestination: String,
            downloadBytes: Int64,
            needsMachORetarget: Bool,
            notes: String? = nil
        ) {
            self.id = id
            self.kind = kind
            self.displayName = displayName
            self.version = version
            self.requiredForBase = requiredForBase
            self.archiveKind = archiveKind
            self.urls = urls
            self.relativeDestination = relativeDestination
            self.downloadBytes = downloadBytes
            self.needsMachORetarget = needsMachORetarget
            self.notes = notes
        }

        public func resolvedURLs(mirrorBaseURL: String?) -> [URL] {
            let google = "https://dl.google.com/android/repository/"
            let mirror = mirrorBaseURL?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return urls.compactMap { raw in
                if let mirror, !mirror.isEmpty, raw.hasPrefix(google) {
                    return URL(string: mirror + "/" + String(raw.dropFirst(google.count)))
                }
                return URL(string: raw)
            }
        }
    }

    public static let basePresetIDs = [
        "jdk-17", "platform-35", "build-tools-35.0.1", "platform-tools-37.0.3", "gradle-8.7"
    ]
    public static let ndkPresetIDs = ["cmake-3.22.1", "ndk-27.3.13750724"]
    public static let localRuntimePresetIDs = ["android-vm-qemu-ios", "android-vm-lineage-arm64"]

    public static let recommendedDefaults: [String: String] = [
        "platform": "35", "buildTools": "35.0.1", "gradle": "8.7",
        "cmake": "3.22.1", "ndk": "27.3.13750724"
    ]

    public static let releases: [Release] = [
        Release(
            id: "jdk-17", kind: "jdk", displayName: "OpenJDK 17（iOS arm64）", version: "17+16",
            requiredForBase: true, archiveKind: .debPair,
            urls: [
                "https://apt.procurs.us/pool/main/iphoneos-arm64/1700/openjdk-17-jre_17+16_iphoneos-arm.deb",
                "https://apt.procurs.us/pool/main/iphoneos-arm64/1700/openjdk-17-jdk_17+16_iphoneos-arm.deb"
            ], relativeDestination: "jdk/17", downloadBytes: 166_000_000, needsMachORetarget: true,
            notes: "通过 libwx_jit.dylib 在 iOS 上运行"
        ),
        Release(
            id: "platform-36", kind: "platform", displayName: "Android 16 SDK Platform（API 36）", version: "36",
            requiredForBase: false, archiveKind: .zip,
            urls: ["https://dl.google.com/android/repository/platform-36_r02.zip"],
            relativeDestination: "sdk/platforms/android-36", downloadBytes: 65_878_410, needsMachORetarget: false,
            notes: "Android 16（API 36）android.jar、资源和 build.prop"
        ),
        Release(
            id: "platform-34", kind: "platform", displayName: "Android 14 SDK Platform（API 34）", version: "34",
            requiredForBase: false, archiveKind: .zip,
            urls: ["https://dl.google.com/android/repository/platform-34-ext7_r03.zip"],
            relativeDestination: "sdk/platforms/android-34", downloadBytes: 63_180_081, needsMachORetarget: false,
            notes: "Android 14（API 34）android.jar、资源和 build.prop"
        ),
        Release(
            id: "platform-33", kind: "platform", displayName: "Android 13 SDK Platform（API 33）", version: "33",
            requiredForBase: false, archiveKind: .zip,
            urls: ["https://dl.google.com/android/repository/platform-33-ext3_r03.zip"],
            relativeDestination: "sdk/platforms/android-33", downloadBytes: 67_334_237, needsMachORetarget: false,
            notes: "Android 13（API 33）android.jar、资源和 build.prop"
        ),
        Release(
            id: "platform-35", kind: "platform", displayName: "Android 15 SDK Platform（API 35）", version: "35",
            requiredForBase: true, archiveKind: .zip,
            urls: ["https://dl.google.com/android/repository/platform-35_r02.zip"],
            relativeDestination: "sdk/platforms/android-35", downloadBytes: 64_273_788, needsMachORetarget: false,
            notes: "android.jar、资源和 build.prop"
        ),
        Release(
            id: "build-tools-36.0.0", kind: "buildTools", displayName: "Android Build-Tools 36.0.0", version: "36.0.0",
            requiredForBase: false, archiveKind: .zip,
            urls: ["https://dl.google.com/android/repository/build-tools_r36_macosx.zip"],
            relativeDestination: "sdk/build-tools/36.0.0", downloadBytes: 79_121_749, needsMachORetarget: true,
            notes: "aapt2、zipalign、aidl、d8 和 apksigner（API 36）"
        ),
        Release(
            id: "build-tools-34.0.0", kind: "buildTools", displayName: "Android Build-Tools 34.0.0", version: "34.0.0",
            requiredForBase: false, archiveKind: .zip,
            urls: ["https://dl.google.com/android/repository/build-tools_r34-macosx.zip"],
            relativeDestination: "sdk/build-tools/34.0.0", downloadBytes: 76_559_180, needsMachORetarget: true,
            notes: "aapt2、zipalign、aidl、d8 和 apksigner（API 34）"
        ),
        Release(
            id: "build-tools-35.0.1", kind: "buildTools", displayName: "Android Build-Tools 35.0.1", version: "35.0.1",
            requiredForBase: true, archiveKind: .zip,
            urls: ["https://dl.google.com/android/repository/build-tools_r35.0.1_macosx.zip"],
            relativeDestination: "sdk/build-tools/35.0.1", downloadBytes: 76_857_925, needsMachORetarget: true,
            notes: "aapt2、zipalign、aidl、d8 和 apksigner"
        ),
        Release(
            id: "platform-tools-37.0.3", kind: "platformTools", displayName: "Android Platform-Tools（无线 ADB）", version: "37.0.3",
            requiredForBase: true, archiveKind: .zip,
            urls: ["https://dl.google.com/android/repository/platform-tools-latest-darwin.zip"],
            relativeDestination: "sdk/platform-tools", downloadBytes: 10_500_000, needsMachORetarget: true,
            notes: "支持无线 pair、connect、install 和 logcat"
        ),
        Release(
            id: "gradle-8.13", kind: "gradle", displayName: "Gradle 8.13", version: "8.13",
            requiredForBase: false, archiveKind: .zip,
            urls: ["https://services.gradle.org/distributions/gradle-8.13-bin.zip"],
            relativeDestination: "gradle/8.13", downloadBytes: 136_983_045, needsMachORetarget: false,
            notes: "适配 AGP 8.5–8.10 与 JDK 17"
        ),
        Release(
            id: "gradle-8.11.1", kind: "gradle", displayName: "Gradle 8.11.1", version: "8.11.1",
            requiredForBase: false, archiveKind: .zip,
            urls: ["https://services.gradle.org/distributions/gradle-8.11.1-bin.zip"],
            relativeDestination: "gradle/8.11.1", downloadBytes: 136_920_070, needsMachORetarget: false,
            notes: "适配 AGP 8.5–8.9 与 JDK 17"
        ),
        Release(
            id: "gradle-8.9", kind: "gradle", displayName: "Gradle 8.9", version: "8.9",
            requiredForBase: false, archiveKind: .zip,
            urls: ["https://services.gradle.org/distributions/gradle-8.9-bin.zip"],
            relativeDestination: "gradle/8.9", downloadBytes: 136_114_148, needsMachORetarget: false,
            notes: "适配 AGP 8.5–8.7 与 JDK 17"
        ),
        Release(
            id: "gradle-8.7", kind: "gradle", displayName: "Gradle 8.7", version: "8.7",
            requiredForBase: true, archiveKind: .zip,
            urls: ["https://services.gradle.org/distributions/gradle-8.7-bin.zip"],
            relativeDestination: "gradle/8.7", downloadBytes: 134_184_980, needsMachORetarget: false,
            notes: "适配 JDK 17 与 Android Gradle Plugin 8.5"
        ),
        Release(
            id: "cmake-3.31.6", kind: "cmake", displayName: "CMake 3.31.6 与 Ninja", version: "3.31.6",
            requiredForBase: false, archiveKind: .zip,
            urls: ["https://dl.google.com/android/repository/cmake-3.31.6-darwin.zip"],
            relativeDestination: "sdk/cmake/3.31.6", downloadBytes: 42_861_179, needsMachORetarget: true,
            notes: "适用于 Gradle externalNativeBuild 的新版 CMake"
        ),
        Release(
            id: "cmake-3.22.1", kind: "cmake", displayName: "CMake 3.22.1 与 Ninja 1.10.2", version: "3.22.1",
            requiredForBase: false, archiveKind: .zip,
            urls: ["https://dl.google.com/android/repository/cmake-3.22.1-darwin.zip"],
            relativeDestination: "sdk/cmake/3.22.1", downloadBytes: 38_200_000, needsMachORetarget: true,
            notes: "NDK 项目的 externalNativeBuild 依赖"
        ),
        Release(
            id: "ndk-30.0.16248370", kind: "ndk", displayName: "Android NDK r30（arm64-v8a）", version: "30.0.16248370",
            requiredForBase: false, archiveKind: .selectiveNDKZip,
            urls: ["https://dl.google.com/android/repository/android-ndk-r30-darwin.zip"],
            relativeDestination: "sdk/ndk/30.0.16248370", downloadBytes: 323_000_000, needsMachORetarget: true,
            notes: "按 HTTP Range 仅下载 arm64-v8a 工具链条目"
        ),
        Release(
            id: "ndk-29.0.14206865", kind: "ndk", displayName: "Android NDK r29（arm64-v8a）", version: "29.0.14206865",
            requiredForBase: false, archiveKind: .selectiveNDKZip,
            urls: ["https://dl.google.com/android/repository/android-ndk-r29-darwin.zip"],
            relativeDestination: "sdk/ndk/29.0.14206865", downloadBytes: 347_000_000, needsMachORetarget: true,
            notes: "按 HTTP Range 仅下载 arm64-v8a 工具链条目"
        ),
        Release(
            id: "ndk-28.2.13676358", kind: "ndk", displayName: "Android NDK r28c（arm64-v8a）", version: "28.2.13676358",
            requiredForBase: false, archiveKind: .selectiveNDKZip,
            urls: ["https://dl.google.com/android/repository/android-ndk-r28c-darwin.zip"],
            relativeDestination: "sdk/ndk/28.2.13676358", downloadBytes: 314_000_000, needsMachORetarget: true,
            notes: "按 HTTP Range 仅下载 arm64-v8a 工具链条目"
        ),
        Release(
            id: "ndk-27.2.12479018", kind: "ndk", displayName: "Android NDK r27c（arm64-v8a）", version: "27.2.12479018",
            requiredForBase: false, archiveKind: .selectiveNDKZip,
            urls: ["https://dl.google.com/android/repository/android-ndk-r27c-darwin.zip"],
            relativeDestination: "sdk/ndk/27.2.12479018", downloadBytes: 276_000_000, needsMachORetarget: true,
            notes: "按 HTTP Range 仅下载 arm64-v8a 工具链条目"
        ),
        Release(
            id: "ndk-27.3.13750724", kind: "ndk", displayName: "Android NDK r27d（arm64-v8a）", version: "27.3.13750724",
            requiredForBase: false, archiveKind: .selectiveNDKZip,
            urls: ["https://dl.google.com/android/repository/android-ndk-r27d-darwin.zip"],
            relativeDestination: "sdk/ndk/27.3.13750724", downloadBytes: 279_000_000, needsMachORetarget: true,
            notes: "按 HTTP Range 仅下载 arm64-v8a 工具链条目"
        ),
        Release(
            id: "ndk-26.3.11579264", kind: "ndk", displayName: "Android NDK r26d（arm64-v8a）", version: "26.3.11579264",
            requiredForBase: false, archiveKind: .selectiveNDKZip,
            urls: ["https://dl.google.com/android/repository/android-ndk-r26d-darwin.zip"],
            relativeDestination: "sdk/ndk/26.3.11579264", downloadBytes: 327_000_000, needsMachORetarget: true,
            notes: "按 HTTP Range 仅下载 arm64-v8a 工具链条目"
        ),
        Release(
            id: "ndk-25.2.9519653", kind: "ndk", displayName: "Android NDK r25c（arm64-v8a）", version: "25.2.9519653",
            requiredForBase: false, archiveKind: .selectiveNDKZip,
            urls: ["https://dl.google.com/android/repository/android-ndk-r25c-darwin.zip"],
            relativeDestination: "sdk/ndk/25.2.9519653", downloadBytes: 237_000_000, needsMachORetarget: true,
            notes: "按 HTTP Range 仅下载 arm64-v8a 工具链条目"
        ),
        Release(
            id: "android-vm-qemu-ios", kind: "localRuntime", displayName: "QEMU ARM64 虚拟机引擎（iOS）", version: "10.0.12",
            requiredForBase: false, archiveKind: .tarArchive,
            urls: ["https://github.com/1103945342/Apelin/releases/download/android-vm-runtime/luros-qemu-aarch64-ios-arm64.tar.zst"],
            relativeDestination: "runtime/qemu", downloadBytes: 22_000_000, needsMachORetarget: false,
            notes: "独立 QEMU 引擎、TCG JIT、VNC、SLIRP 与 UEFI 固件；支持 iOS 16 及以上"
        ),
        Release(
            id: "android-vm-lineage-arm64", kind: "localRuntime", displayName: "LineageOS Android ARM64 虚拟机镜像", version: "24.0-20261129",
            requiredForBase: false, archiveKind: .zip,
            urls: ["https://github.com/jqssun/android-lineage-qemu/releases/download/v2026.11.29/UTM-VM-lineage-24.0-20261129-jqssun-virtio_arm64only.zip"],
            relativeDestination: "runtime/vm-image", downloadBytes: 1_122_000_000, needsMachORetarget: false,
            notes: "完整 LineageOS ARM64 虚拟机镜像，支持 Compose、NDK 与真实 ADB"
        ),
        Release(
            id: "android-vm-kernarium-ios17", kind: "localRuntime", displayName: "Kernarium Linux 6.18 UML 引擎（iOS 17+ 测试版）", version: "1.2-ios17",
            requiredForBase: false, archiveKind: .tarArchive,
            urls: ["https://github.com/1103945342/Apelin/releases/download/android-vm-runtime/luros-kernarium-ios17-arm64.tar.zst"],
            relativeDestination: "runtime/kernarium", downloadBytes: 45_000_000, needsMachORetarget: false,
            notes: "原生 Linux UML、ARM64 JIT、Mesa 软件渲染及 VNC/ADB；仅限 iOS 17+"
        ),
        Release(
            id: "android-vm-kernarium-lineage24", kind: "localRuntime", displayName: "Kernarium LineageOS 24 系统根目录与内核", version: "24-r33",
            requiredForBase: false, archiveKind: .tarArchive,
            urls: ["https://github.com/imxieyi/Kernarium/releases/download/andarium-1.2/lineage24-mainline6.18-4k-20261201-los24-r33.tar.gz"],
            relativeDestination: "runtime/kernarium-rootfs", downloadBytes: 1_096_000_000, needsMachORetarget: false,
            notes: "与 Kernarium 引擎配套的官方 LineageOS 24 客体镜像"
        )
    ]

    public static func release(id: String) -> Release? { releases.first { $0.id == id } }

    public static func expand(componentIDs: [String]) -> [Release] {
        var ids: [String] = []
        for id in componentIDs {
            switch id {
            case "base": ids.append(contentsOf: basePresetIDs)
            case "ndk": ids.append(contentsOf: ndkPresetIDs)
            case "local-runtime": ids.append(contentsOf: localRuntimePresetIDs)
            default: ids.append(id)
            }
        }
        var seen = Set<String>()
        return ids.compactMap { id in
            guard seen.insert(id).inserted else { return nil }
            return release(id: id)
        }
    }

    public static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = lhs.split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "+" }).map { Int($0) ?? -1 }
        let b = rhs.split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "+" }).map { Int($0) ?? -1 }
        for i in 0 ..< max(a.count, b.count) {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av < bv ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    /// 只保留 NDK 的 arm64-v8a sysroot 与 Clang/LLD 必需宿主工具。
    public static func shouldIncludeNDKEntry(_ archivePath: String) -> Bool {
        guard !archivePath.hasSuffix("/") else { return false }
        let components = archivePath.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count >= 2, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !archivePath.hasPrefix("/"), !archivePath.contains("\\"), !archivePath.utf8.contains(0) else { return false }
        let relative = components.dropFirst().joined(separator: "/")
        if ["source.properties", "NOTICE", "NOTICE.toolchain", "ndk-build"].contains(relative) { return true }
        if relative.hasPrefix("meta/") || relative.hasPrefix("build/") { return true }
        let prefix = "toolchains/llvm/prebuilt/darwin-x86_64/"
        guard relative.hasPrefix(prefix) else { return false }
        let subpath = String(relative.dropFirst(prefix.count))
        if subpath.hasPrefix("bin/") {
            let binary = String(subpath.dropFirst(4))
            let required: Set<String> = ["clang", "clang++", "clang-18", "lld", "ld.lld", "ld", "llvm-ar", "llvm-ranlib", "llvm-strip", "llvm-objcopy", "llvm-objdump", "llvm-readelf", "llvm-readobj", "llvm-nm", "llvm-strings", "llvm-size", "llvm-symbolizer"]
            let versionedClang = binary.hasPrefix("clang-") && Int(binary.dropFirst("clang-".count)) != nil
                || binary.hasPrefix("clang++-") && Int(binary.dropFirst("clang++-".count)) != nil
            return required.contains(binary) || versionedClang || binary.hasPrefix("aarch64-linux-android")
        }
        if subpath.hasPrefix("lib/") {
            let excluded = ["/i386/", "/x86_64/", "/arm/", "/riscv64/", "libclang.dylib", "liblldb", "libLTO", "python3"]
            if excluded.contains(where: subpath.contains) { return false }
            if (subpath.hasSuffix(".a") || subpath.hasSuffix(".o")), subpath.contains("/linux/"), !subpath.contains("aarch64") {
                return false
            }
            return true
        }
        if subpath.hasPrefix("sysroot/usr/lib/") { return subpath.hasPrefix("sysroot/usr/lib/aarch64-linux-android/") }
        if subpath.hasPrefix("sysroot/") { return true }
        return ["AndroidVersion.txt", "MODULE_LICENSE_APACHE2", "NOTICE"].contains(subpath)
    }

    public static func patchGradleScriptRootfsPrefix(at url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        var text = try String(contentsOf: url, encoding: .utf8)
        let line = "APP_HOME=${APP_HOME#/rootfs}"
        guard !text.contains(line) else { return }
        let needles = [
            "APP_HOME=$( cd \"${APP_HOME:-./}..\" > /dev/null && pwd -P ) || exit",
            "APP_HOME=$( cd \"${APP_HOME:-./}\" > /dev/null && pwd -P ) || exit",
            "APP_HOME=$( cd -P \"${APP_HOME:-./}\" > /dev/null && printf '%s\\n' \"$PWD\" ) || exit"
        ]
        guard let needle = needles.first(where: text.contains) else { return }
        text = text.replacingOccurrences(of: needle, with: needle + "\n" + line)
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    public static func writeStandardLicenses(in sdkRoot: URL) throws {
        let directory = sdkRoot.appendingPathComponent("licenses", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let value = "\n24333f8a63b6825ea9c5514f83c2829b004d1fee\n8933bad161af4178b1185d1a37fbf41ea5269c55\nd56f5187479451eabf01fb78af6dfcb131a6481e\n"
        try Data(value.utf8).write(to: directory.appendingPathComponent("android-sdk-license"), options: .atomic)
    }
}
