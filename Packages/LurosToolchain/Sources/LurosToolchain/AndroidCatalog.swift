import Foundation

/// Curated catalog of Android development components verified to run on
/// jailbroken iOS 16+ (arm64/arm64e, roothide and rootless) via Mach-O
/// retargeting and the bundled `libwx_jit.dylib` W^X runtime shim.
public enum AndroidCatalog {
    public enum ArchiveKind: String, Codable, Sendable {
        case zip
        case selectiveNDKZip
        case debPair
    }

    public struct Release: Sendable, Equatable {
        public let id: String
        public let kind: String
        public let displayName: String
        public let version: String
        public let requiredForBase: Bool
        public let archiveKind: ArchiveKind
        /// Primary download URLs (one for zip/selectiveNDKZip, two for debPair: JRE + JDK).
        public let urls: [String]
        /// Destination path relative to `~/Documents/com.xyzl.idetest/Android/`.
        public let relativeDestination: String
        /// Expected download bytes (for selective NDK, the pruned transfer budget).
        public let downloadBytes: Int64
        /// Whether extracted Mach-O binaries require platform retargeting + dynamic-codesigning.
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

        /// Resolves download URLs, rewriting Google's `dl.google.com/android/repository/`
        /// prefix when the user configured a custom mirror base URL.
        public func resolvedURLs(mirrorBaseURL: String?) -> [URL] {
            let googlePrefix = "https://dl.google.com/android/repository/"
            let mirror = mirrorBaseURL?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return urls.compactMap { raw in
                if let mirror, !mirror.isEmpty, raw.hasPrefix(googlePrefix) {
                    let tail = raw.dropFirst(googlePrefix.count)
                    return URL(string: "\(mirror)/\(tail)")
                }
                return URL(string: raw)
            }
        }
    }

    public static let basePresetIDs: [String] = [
        "jdk-17",
        "platform-35",
        "build-tools-35.0.1",
        "platform-tools-37.0.3",
        "gradle-8.7",
    ]

    public static let ndkPresetIDs: [String] = [
        "cmake-3.22.1",
        "ndk-27.3.13750724",
    ]

    public static let releases: [Release] = [
        Release(
            id: "jdk-17",
            kind: "jdk",
            displayName: "OpenJDK 17 (iOS arm64)",
            version: "17+16",
            requiredForBase: true,
            archiveKind: .debPair,
            urls: [
                "https://apt.procurs.us/pool/main/iphoneos-arm64/1700/openjdk-17-jre_17+16_iphoneos-arm.deb",
                "https://apt.procurs.us/pool/main/iphoneos-arm64/1700/openjdk-17-jdk_17+16_iphoneos-arm.deb",
            ],
            relativeDestination: "jdk/17",
            downloadBytes: 166_000_000,
            needsMachORetarget: true,
            notes: "Runs in mixed JIT mode via libwx_jit.dylib"
        ),
        Release(
            id: "platform-35",
            kind: "platform",
            displayName: "Android 15 SDK Platform (API 35)",
            version: "35",
            requiredForBase: true,
            archiveKind: .zip,
            urls: [
                "https://dl.google.com/android/repository/platform-35_r02.zip",
            ],
            relativeDestination: "sdk/platforms/android-35",
            downloadBytes: 64_273_788,
            needsMachORetarget: false,
            notes: "Platform android.jar, resources, and build.prop"
        ),
        Release(
            id: "build-tools-35.0.1",
            kind: "buildTools",
            displayName: "Android Build-Tools 35.0.1",
            version: "35.0.1",
            requiredForBase: true,
            archiveKind: .zip,
            urls: [
                "https://dl.google.com/android/repository/build-tools_r35.0.1_macosx.zip",
            ],
            relativeDestination: "sdk/build-tools/35.0.1",
            downloadBytes: 76_857_925,
            needsMachORetarget: true,
            notes: "aapt2, zipalign, aidl, d8.jar, apksigner.jar"
        ),
        Release(
            id: "platform-tools-37.0.3",
            kind: "platformTools",
            displayName: "Android Platform-Tools (Wireless ADB)",
            version: "37.0.3",
            requiredForBase: true,
            archiveKind: .zip,
            urls: [
                "https://dl.google.com/android/repository/platform-tools-latest-darwin.zip",
            ],
            relativeDestination: "sdk/platform-tools",
            downloadBytes: 10_500_000,
            needsMachORetarget: true,
            notes: "Wireless adb pair/connect/install/logcat"
        ),
        Release(
            id: "gradle-8.7",
            kind: "gradle",
            displayName: "Gradle 8.7",
            version: "8.7",
            requiredForBase: true,
            archiveKind: .zip,
            urls: [
                "https://services.gradle.org/distributions/gradle-8.7-bin.zip",
            ],
            relativeDestination: "gradle/8.7",
            downloadBytes: 134_184_980,
            needsMachORetarget: false,
            notes: "Compatible with AGP 8.5 and Kotlin 1.9/2.0 on JDK 17"
        ),
        Release(
            id: "cmake-3.22.1",
            kind: "cmake",
            displayName: "CMake 3.22.1 & Ninja 1.10.2",
            version: "3.22.1",
            requiredForBase: false,
            archiveKind: .zip,
            urls: [
                "https://dl.google.com/android/repository/cmake-3.22.1-darwin.zip",
            ],
            relativeDestination: "sdk/cmake/3.22.1",
            downloadBytes: 38_200_000,
            needsMachORetarget: true,
            notes: "Required for Gradle externalNativeBuild CMake projects"
        ),
        Release(
            id: "ndk-27.3.13750724",
            kind: "ndk",
            displayName: "Android NDK r27d (arm64-v8a selective)",
            version: "27.3.13750724",
            requiredForBase: false,
            archiveKind: .selectiveNDKZip,
            urls: [
                "https://dl.google.com/android/repository/android-ndk-r27d-darwin.zip",
            ],
            relativeDestination: "sdk/ndk/27.3.13750724",
            downloadBytes: 279_000_000,
            needsMachORetarget: true,
            notes: "Selectively fetches arm64-v8a sysroot + Clang 18 + LLD 18 via HTTP Range (~266 MB vs 800 MB)"
        ),
    ]

    public static func release(id: String) -> Release? {
        releases.first { $0.id == id }
    }

    /// Expands preset aliases (`"base"`, `"ndk"`) into ordered component IDs.
    public static func expand(componentIDs: [String]) -> [Release] {
        var expanded: [String] = []
        for id in componentIDs {
            switch id {
            case "base": expanded.append(contentsOf: basePresetIDs)
            case "ndk": expanded.append(contentsOf: ndkPresetIDs)
            default: expanded.append(id)
            }
        }
        var seen: Set<String> = []
        var result: [Release] = []
        for id in expanded where !seen.contains(id) {
            seen.insert(id)
            if let release = release(id: id) {
                result.append(release)
            }
        }
        return result
    }

    /// Filter for selective NDK r27d arm64-v8a extraction: keeps full CMake
    /// integration, Clang 18, LLD 18, llvm-ar/strip/objcopy/readobj, and the
    /// complete aarch64-linux-android Bionic/C++ sysroot while skipping unused
    /// host analyzers (clangd, clang-tidy, llvm-bolt, simpleperf, shader-tools)
    /// and non-arm64 target libraries.
    public static func shouldIncludeNDKEntry(_ zipEntryPath: String) -> Bool {
        guard !zipEntryPath.hasSuffix("/") else { return false }
        let rel: String
        if let slash = zipEntryPath.firstIndex(of: "/") {
            rel = String(zipEntryPath[zipEntryPath.index(after: slash)...])
        } else {
            rel = zipEntryPath
        }
        if ["source.properties", "NOTICE", "NOTICE.toolchain", "ndk-build"].contains(rel) {
            return true
        }
        if rel.hasPrefix("meta/") || rel.hasPrefix("build/") {
            return true
        }
        let toolchainPrefix = "toolchains/llvm/prebuilt/darwin-x86_64/"
        guard rel.hasPrefix(toolchainPrefix) else { return false }
        let sub = String(rel.dropFirst(toolchainPrefix.count))
        if sub.hasPrefix("bin/") {
            let binary = String(sub.dropFirst(4))
            let needed: Set<String> = [
                "clang", "clang++", "clang-18", "lld", "ld.lld", "ld",
                "llvm-ar", "llvm-ranlib", "llvm-strip", "llvm-objcopy", "llvm-objdump",
                "llvm-readelf", "llvm-readobj", "llvm-nm", "llvm-strings", "llvm-size",
                "llvm-symbolizer",
            ]
            return needed.contains(binary) || binary.hasPrefix("aarch64-linux-android")
        }
        if sub.hasPrefix("lib/") {
            let excluded = ["/i386/", "/x86_64/", "/arm/", "/riscv64/", "libclang.dylib", "liblldb", "libLTO", "python3"]
            if excluded.contains(where: { sub.contains($0) }) {
                return false
            }
            if (sub.hasSuffix(".a") || sub.hasSuffix(".o")), sub.contains("/linux/"), !sub.contains("aarch64") {
                return false
            }
            return true
        }
        if sub.hasPrefix("sysroot/") {
            if sub.hasPrefix("sysroot/usr/lib/") {
                return sub.hasPrefix("sysroot/usr/lib/aarch64-linux-android/")
            }
            return true
        }
        return ["AndroidVersion.txt", "MODULE_LICENSE_APACHE2", "NOTICE"].contains(sub)
    }

    /// Strips roothide's `/rootfs` prefix from `APP_HOME` inside Gradle's shell
    /// launcher (`bin/gradle` or `gradlew`) so `-javaagent` opens cleanly.
    public static func patchGradleScriptRootfsPrefix(at scriptURL: URL) throws {
        guard FileManager.default.fileExists(atPath: scriptURL.path) else { return }
        var content = try String(contentsOf: scriptURL, encoding: .utf8)
        let fixLine = "APP_HOME=${APP_HOME#/rootfs}"
        guard !content.contains(fixLine) else { return }
        let targets = [
            "APP_HOME=$( cd \"${APP_HOME:-./}..\" > /dev/null && pwd -P ) || exit",
            "APP_HOME=$( cd \"${APP_HOME:-./}\" > /dev/null && pwd -P ) || exit",
            "APP_HOME=$( cd -P \"${APP_HOME:-./}\" > /dev/null && printf '%s\\n' \"$PWD\" ) || exit",
        ]
        for needle in targets {
            if content.contains(needle) {
                content = content.replacingOccurrences(of: needle, with: "\(needle)\n\(fixLine)")
                try Data(content.utf8).write(to: scriptURL, options: .atomic)
                return
            }
        }
    }

    /// Writes standard Android SDK license acceptances so AGP can read SDK
    /// packages and platform-tools without interactive prompts.
    public static func writeStandardLicenses(in sdkRoot: URL) throws {
        let licensesDir = sdkRoot.appendingPathComponent("licenses", isDirectory: true)
        try FileManager.default.createDirectory(at: licensesDir, withIntermediateDirectories: true)
        let sdkLicense = "\n24333f8a63b6825ea9c5514f83c2829b004d1fee\n8933bad161af4178b1185d1a37fbf41ea5269c55\nd56f5187479451eabf01fb78af6dfcb131a6481e\n"
        try Data(sdkLicense.utf8).write(
            to: licensesDir.appendingPathComponent("android-sdk-license"),
            options: .atomic
        )
    }
}
