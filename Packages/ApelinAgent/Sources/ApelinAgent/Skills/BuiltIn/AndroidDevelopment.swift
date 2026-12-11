extension BuiltInSkills {
    static let androidDevelopment = SkillDocument(
        name: "apelin-android-development",
        description: "在越狱 iOS 设备上使用 Android 工具链开发、构建、签名、部署和调试标准 Android APK：模板、SDK/Gradle/NDK/CMake 版本、JVM 内存、Release 密钥库和无线 ADB。",
        body: """
        # Android 开发

        使用 Apelin 的 Android 能力在本机生成标准 Gradle Android 项目并构建 `.apk`。Android 项目只产生 APK，不是 Debian 或 IPA 包。构建运行在设备上的 OpenJDK 17、Gradle、Android SDK、Build-Tools 和可选 NDK/CMake 上；Android 工具中的 arm64 Mach-O 会在安装时按 iOS 运行环境重定位并重新签名。

        ## 先检查环境

        - 构建或部署前在 **设置 ▸ 环境 ▸ Android** 查看环境状态，确认 `baseReady`、`ndkReady`、已安装的 `components`、默认 `platform`、`buildTools`、`gradle`、`cmake` 和 `ndk` 版本。
        - 需要的 SDK Platform、Build-Tools、Gradle、NDK 或 CMake 未安装，或自检失败时，先让用户在 **设置 ▸ 环境 ▸ Android** 中安装或切换版本；可在此设置区域镜像。
        - 组件可并行安装多个版本。项目声明的版本优先，其次使用 Android 设置中的默认版本，再其次选择已安装的最高兼容版本。

        ## 创建或导入项目

        - 使用 `apelin_project_create` 创建 Android 模板，不传 iOS 的 `output_format`：
          - `wiki.qaq.apelin.android/kotlin-views`：Kotlin + Android Views；
          - `wiki.qaq.apelin.android/kotlin-compose`：Kotlin + Jetpack Compose；
          - `wiki.qaq.apelin.android/kotlin-ndk-cmake`：Kotlin + JNI/C++，需要 NDK 和 CMake。
        - Android 模板的可选参数包括 `applicationId`、`compileSdk`、`minSdk`、`targetSdk`、`buildToolsVersion`、`gradleVersion`、`ndkVersion` 和 `cmakeVersion`。应用标识必须是合法的至少两段标识符。
        - Android 工程清单的 `android` 配置还可声明 `module`、`maxHeapMB`、`keystoreID` 和 `extraGradleArgs`。版本和内存限制必须经过项目校验。
        - 导入 Git 仓库时，只有同时具备 `settings.gradle`/`settings.gradle.kts` 和 Android application 模块的标准 Gradle 仓库才会被识别；系统会读取 `applicationId`、`namespace`、`compileSdk`、`minSdk`、`targetSdk`、Build-Tools、NDK、CMake 和 Gradle Wrapper 版本。明确的非 Android 工程或外部构建工程不会被误识别。

        ## 构建 APK

        - 始终调用 `apelin_project_build`，不要在 `shell_run` 中手动运行 Gradle。构建管线负责解析项目版本、设置 `JAVA_HOME`、`ANDROID_HOME`、JVM 参数、`DYLD_INSERT_LIBRARIES` 和 AAPT2 覆盖路径。
        - Debug 构建执行对应模块的 `assembleDebug`；Release 构建执行 `assembleRelease`，并在临时 init script 中注入托管密钥库，密码不会写进仓库或构建日志。
        - 构建会禁用 Gradle daemon、文件系统 watcher、Kotlin daemon，并让 Kotlin 编译器在同一个 JVM 内运行；内存预算按设备内存和性能档位计算。仅在确实需要固定上限时设置 `maxHeapMB`。
        - Gradle 成功后必须用 `apksigner verify --verbose` 验证签名，用 `aapt2 dump badging` 读取真实包标识、版本和 ABI；验证前后 APK 字节发生变化时不得登记产物。
        - APK 构建产物格式为 `apk`，架构来自 APK 的真实 `native-code`，通常为 `arm64-v8a`。不要把 APK 交给 iOS 的包安装、包发布或 Debian 分发工具；用 Android 本地预览界面运行 APK，或从分发页面分享 APK。

        ## SDK、Gradle、NDK 和内存约束

        - 项目声明的 `compileSdk`、`buildToolsVersion`、`gradleVersion`、`ndkVersion` 和 `cmakeVersion` 必须与已安装组件匹配。较旧 AGP 配合较新的 compileSdk 时，在 `gradle.properties` 保留对应的 unsupported compile SDK 抑制项。
        - 设备上的 OpenJDK 17 使用 iOS 兼容的 JIT 运行方式。不要把宿主机路径、临时路径或动态 jbroot 绝对路径写入工程文件。
        - NDK 为选择性下载，只保留 `arm64-v8a` sysroot、Clang/LLD 和必需工具。NDK 项目在 Gradle 中必须限制 `abiFilters += listOf("arm64-v8a")`；请求 armeabi-v7a、x86 或 x86_64 会失败。
        - 首次 Gradle 构建可能下载 Maven/AGP/Kotlin 依赖，缓存位于 Android 数据目录，可在存储设置中清理；后续构建复用缓存。

        ## Release 签名

        - Release 构建必须先配置签名；项目检查和构建阶段都会拒绝未签名 Release。
        - 在 **设置 ▸ 环境 ▸ Android** 或分发页面创建托管 RSA-2048 密钥库，并通过 `keystoreID` 绑定。密钥库和密码保存在 Android 数据目录的受限位置，绝不提交到 Git。

        ## 无线 ADB 与调试

        - 在 **设置 ▸ 环境 ▸ Android** 查看已连接设备。需要配对时，在 Android 开发者选项中打开无线调试，再按设置界面的提示输入配对地址和配对码；随后用界面连接设备，并在设备详情中查看 Logcat。
        - 要运行构建产物，可在 Android 本地预览界面启动虚拟机并选择 APK。预览中的 Logcat 与 guest shell 属于本地虚拟机；它们不是连接到外部 Android 设备的无线 ADB 会话。

        ## 本地 Android 虚拟机

        - 本地运行时是可选能力，组件包括 QEMU ARM64 引擎、Android ARM64 镜像，以及 iOS 17+ 可选的 Kernarium 引擎和 LineageOS 根文件系统。
        - 在项目的 Android 本地预览界面查看运行状态，启动、暂停或停止虚拟机，并执行 guest shell 或运行 APK。
        - QEMU/Kernarium 的 VNC 画面使用本机回环端口 5900，转发 ADB 使用 15555。构建前可以自动暂停运行时释放内存，但不会删除磁盘镜像。
        - 只接受运行时数据目录中已导入且路径受控的引擎和镜像；进程监督必须核对真实可执行文件路径，不能只相信持久化 PID。
        """,
    )
}
