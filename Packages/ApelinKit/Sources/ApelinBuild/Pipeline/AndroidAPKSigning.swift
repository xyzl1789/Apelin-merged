import ApelinCore
import ApelinProject
import ApelinProtocol
import Darwin
import Foundation

public extension AndroidGradleBuild {
    /// 只解析显式绑定的已登记密钥，不猜测其他密钥，也不读取旧明文密码文件。
    static func resolveSigning(
        for project: ResolvedAndroidProject,
        dataFolder: DataFolder,
        secrets: any AndroidSigningSecretStore = KeychainAndroidSigningSecretStore()
    ) throws -> SigningCredentials? {
        guard let id = project.config.keystoreID else { return nil }
        guard AndroidSigningSecret.isValidID(id) else { throw BuildFailure("Android 密钥库 ID 无效。") }
        struct Registry: Decodable { var keystores: PreservedList<AndroidKeystoreSummary> }
        let registry: Registry
        do {
            registry = try JSONCoding.decode(Registry.self, from: Data(contentsOf: dataFolder.androidRegistry))
        } catch {
            throw BuildFailure("无法读取 Android 密钥库注册表；原文件已保留。")
        }
        guard let item = registry.keystores.items.first(where: { $0.id == id && $0.managed }),
              item.relativePath == "keystores/\(id).jks",
              let root = CanonicalPath.resolve(dataFolder.androidKeystores.path),
              let path = CanonicalPath.resolve(dataFolder.android.appendingPathComponent(item.relativePath).path),
              CanonicalPath.isCanonical(path, inside: root), path != root else {
            throw BuildFailure("绑定的 Android 密钥库不存在，或路径越出密钥库目录。")
        }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0, FileManager.default.isReadableFile(atPath: path) else {
            throw BuildFailure("Android 密钥库不是可读取的私有普通文件，请检查其权限。")
        }
        guard let secret = try secrets.load(id: id), secret.isValid, secret.alias == item.alias else {
            throw BuildFailure("Android 密钥库缺少对应的钥匙串密码或别名不一致；未尝试其他密钥。")
        }
        return SigningCredentials(keystorePath: path, alias: secret.alias, storePassword: secret.storePassword, keyPassword: secret.keyPassword)
    }

    /// 只交给当前 Gradle 子进程，不写入参数、日志、初始化脚本或可恢复任务。
    static func signingEnvironment(_ signing: SigningCredentials?, base: [String: String]) -> [String: String] {
        var result = base
        for key in ["APELIN_ANDROID_KEYSTORE", "APELIN_ANDROID_KEY_ALIAS", "APELIN_ANDROID_STORE_PASS", "APELIN_ANDROID_KEY_PASS"] {
            result.removeValue(forKey: key)
        }
        if let signing {
            result["APELIN_ANDROID_KEYSTORE"] = signing.keystorePath
            result["APELIN_ANDROID_KEY_ALIAS"] = signing.alias
            result["APELIN_ANDROID_STORE_PASS"] = signing.storePassword
            result["APELIN_ANDROID_KEY_PASS"] = signing.keyPassword
        }
        return result
    }

    /// 插件输出即使回显密码也不能进入日志或错误诊断。
    static func redactSigningOutput(_ text: String, signing: SigningCredentials?) -> String {
        guard let signing else { return text }
        let values = Set([signing.storePassword, signing.keyPassword]).filter { !$0.isEmpty }.sorted { $0.count > $1.count }
        return values.reduce(text) { $0.replacingOccurrences(of: $1, with: "[已隐藏]") }
    }

    /// 在 Android 插件完成配置后覆盖 Release 签名；脚本本身没有任何密钥值。
    static var releaseSigningInitScript: String {
        """
        allprojects { project ->
            project.plugins.withId("com.android.application") {
                project.afterEvaluate {
                    def ks = System.getenv("APELIN_ANDROID_KEYSTORE")
                    def alias = System.getenv("APELIN_ANDROID_KEY_ALIAS")
                    def sp = System.getenv("APELIN_ANDROID_STORE_PASS")
                    def kp = System.getenv("APELIN_ANDROID_KEY_PASS")
                    if (!ks || !alias || !sp || !kp) {
                        throw new GradleException("Android Release 签名凭据不完整。")
                    }
                    def android = project.extensions.getByName("android")
                    def sc = android.signingConfigs.maybeCreate("apelinManagedRelease")
                    sc.storeFile = project.file(ks)
                    sc.storePassword = sp
                    sc.keyAlias = alias
                    sc.keyPassword = kp
                    android.buildTypes.getByName("release").signingConfig = sc
                }
            }
        }
        """
    }
}
