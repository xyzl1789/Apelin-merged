import Foundation

/// 安卓环境独立位于现有用户数据目录；只在使用时解析，不保存 bootstrap 的绝对路径。
public extension DataFolder {
    var android: URL { root.appendingPathComponent("Android", isDirectory: true) }
    var androidRegistry: URL { android.appendingPathComponent("registry.json") }
    var androidJobs: URL { android.appendingPathComponent("jobs", isDirectory: true) }
    var androidJDK: URL { android.appendingPathComponent("jdk", isDirectory: true) }
    var androidSDK: URL { android.appendingPathComponent("sdk", isDirectory: true) }
    var androidGradle: URL { android.appendingPathComponent("gradle", isDirectory: true) }
    var androidGradleHome: URL { android.appendingPathComponent("gradle-home", isDirectory: true) }
    var androidKeystores: URL { android.appendingPathComponent("keystores", isDirectory: true) }
    var androidRuntime: URL { android.appendingPathComponent("runtime", isDirectory: true) }
}
