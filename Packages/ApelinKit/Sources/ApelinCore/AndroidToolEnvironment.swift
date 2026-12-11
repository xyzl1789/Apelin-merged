import Foundation

/// Android 工具环境无法构造时的 Core 层错误；协议层在调用边界映射为 ApelinError。
public struct AndroidToolEnvironmentFailure: Error, LocalizedError, Sendable, CustomStringConvertible {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
    public var description: String { message }
}

/// 只供 Android 工具子进程使用；前缀由宿主提供，不从固定越狱路径猜测。
public enum AndroidToolEnvironment {
    public static func make(dataFolder: DataFolder, installRoot: String, home: String) throws -> [String: String] {
        guard !installRoot.isEmpty, !CanonicalPath.containsNUL(installRoot),
              let root = CanonicalPath.resolve(installRoot) else {
            throw AndroidToolEnvironmentFailure("无法解析 Android 工具的安装根目录")
        }
        let prefix = root == "/" ? "" : root
        let shellCandidates = ["\(prefix)/usr/bin/dash", "\(prefix)/bin/sh", "\(prefix)/usr/bin/sh", "/bin/sh"]
        guard let shell = shellCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw AndroidToolEnvironmentFailure("Android 工具所需的 shell 不存在")
        }
        let library = URL(fileURLWithPath: root).appendingPathComponent("Applications/Apelin.app/Frameworks/libwx_jit.dylib")
        let frameworks = library.deletingLastPathComponent()
        guard let frameworkRoot = CanonicalPath.resolve(frameworks.path),
              let shim = CanonicalPath.resolve(library.path),
              CanonicalPath.isCanonical(shim, inside: frameworkRoot), shim != frameworkRoot,
              FileManager.default.isReadableFile(atPath: shim) else {
            throw AndroidToolEnvironmentFailure("Android JIT 兼容库缺失；请安装包含该组件的完整应用包")
        }
        return [
            "HOME": home,
            "PATH": "\(prefix)/usr/bin:\(prefix)/bin:/usr/bin:/bin",
            "APELIN_ANDROID_SH": shell,
            "DYLD_INSERT_LIBRARIES": shim,
            "JAVA_TOOL_OPTIONS": "-XX:ReservedCodeCacheSize=64m -XX:-UseCompressedClassPointers -XX:+UseCompressedOops",
            "ANDROID_HOME": dataFolder.androidSDK.path,
            "ANDROID_SDK_ROOT": dataFolder.androidSDK.path,
            "GRADLE_USER_HOME": dataFolder.androidGradleHome.path,
        ]
    }
}
