// Copyright (c) 2026 OwnGoal Studio and the Luros contributors
// SPDX-License-Identifier: MIT
// 安卓模板移植自 c440cad6527cf8c0ed8834ce7bc82dac0958c478；完整许可见本目录 LICENSE。
import ApelinCore
import ApelinProtocol
import Foundation

/// 内置安卓模板；标识属于正式产品，不使用上游测试安装身份。
public enum AndroidTemplateID: String, Codable, Sendable, CaseIterable {
    case kotlinViews = "wiki.qaq.apelin.android/kotlin-views"
    case kotlinCompose = "wiki.qaq.apelin.android/kotlin-compose"
    case kotlinNDKCMake = "wiki.qaq.apelin.android/kotlin-ndk-cmake"

    public static let extensionID = "wiki.qaq.apelin.dev.android"

    public var displayName: String {
        switch self {
        case .kotlinViews: "安卓应用（Kotlin）"
        case .kotlinCompose: "安卓应用（Jetpack Compose）"
        case .kotlinNDKCMake: "安卓应用（Kotlin + NDK C++）"
        }
    }

    public var summary: String {
        switch self {
        case .kotlinViews: "标准 Gradle + Kotlin 安卓应用，不依赖大型界面库，适合在设备上快速构建。"
        case .kotlinCompose: "标准 Gradle + Jetpack Compose + Material 3 应用，兼容 Android Studio。"
        case .kotlinNDKCMake: "标准 Gradle + Kotlin + C++17 JNI 应用，使用 NDK r27d 与 CMake externalNativeBuild。"
        }
    }

    public var requiresNDK: Bool { self == .kotlinNDKCMake }
}

public extension AndroidProject {
    /// 只向创建过程拥有的空暂存目录写入模板，不写入或替换已有项目。
    static func writeTemplate(
        _ template: AndroidTemplateID,
        name: String,
        applicationId: String,
        config: AndroidProjectConfig? = nil,
        into staging: URL
    ) throws {
        let config = config ?? AndroidProjectConfig(
            templateID: template.rawValue,
            applicationId: applicationId,
            ndkEnabled: template.requiresNDK
        )
        guard config.applicationId == applicationId, config.module == "app",
              config.ndkEnabled == template.requiresNDK
        else { throw ApelinError(.badRequest, "模板配置与应用标识、模块或 NDK 类型不一致。") }
        try config.validate()
        let fm = FileManager.default
        guard try fm.contentsOfDirectory(atPath: staging.path).allSatisfy({ $0 == ProjectStore.projectFileName }) else {
            throw ApelinError(.conflict, "模板只能写入空的项目暂存目录。")
        }
        let packagePath = applicationId.replacingOccurrences(of: ".", with: "/")
        let source = staging.appendingPathComponent("app/src/main/java/\(packagePath)", isDirectory: true)
        let values = staging.appendingPathComponent("app/src/main/res/values", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createDirectory(at: values, withIntermediateDirectories: true)
        try writeAndroidText(settingsGradleKts(name: name), to: staging.appendingPathComponent("settings.gradle.kts"))
        try writeAndroidText(rootBuildGradleKts(), to: staging.appendingPathComponent("build.gradle.kts"))
        try writeAndroidText(gradleProperties(compileSdk: config.compileSdk), to: staging.appendingPathComponent("gradle.properties"))
        try writeAndroidText(appBuildGradleKts(template: template, config: config), to: staging.appendingPathComponent("app/build.gradle.kts"))
        try writeAndroidText(manifestXML(), to: staging.appendingPathComponent("app/src/main/AndroidManifest.xml"))
        try writeAndroidText(stringsXML(appName: name), to: values.appendingPathComponent("strings.xml"))
        try writeAndroidText(".gradle/\nlocal.properties\nbuild/\napp/build/\napp/.cxx/\n*.iml\n.idea/\n", to: staging.appendingPathComponent(".gitignore"))
        let activity: String
        switch template {
        case .kotlinViews:
            activity = mainActivityViews(packageName: applicationId, appName: name)
        case .kotlinCompose:
            activity = mainActivityCompose(packageName: applicationId, appName: name)
        case .kotlinNDKCMake:
            let cpp = staging.appendingPathComponent("app/src/main/cpp", isDirectory: true)
            try fm.createDirectory(at: cpp, withIntermediateDirectories: true)
            // 固定合法库名，不把任意项目名称直接拼进 CMake 标识符。
            let library = "native_greeting"
            try writeAndroidText(cmakeLists(libName: library), to: cpp.appendingPathComponent("CMakeLists.txt"))
            try writeAndroidText(nativeLibCPP(packageName: applicationId), to: cpp.appendingPathComponent("native-lib.cpp"))
            activity = mainActivityNDK(packageName: applicationId, appName: name, libName: library)
        }
        try writeAndroidText(activity, to: source.appendingPathComponent("MainActivity.kt"))
    }

    private static func writeAndroidText(_ text: String, to url: URL) throws {
        try Data((text + "\n").utf8).write(to: url, options: .withoutOverwriting)
    }

    /// Kotlin 和 Gradle 的字符串插值也必须转义，尤其是项目名称里的 `$`。
    private static func kotlinString(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    private static func settingsGradleKts(name: String) -> String {
        """
        pluginManagement {
            repositories {
                google()
                mavenCentral()
                gradlePluginPortal()
            }
        }

        dependencyResolutionManagement {
            repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
            repositories {
                google()
                mavenCentral()
            }
        }

        rootProject.name = "\(kotlinString(name))"
        include(":app")
        """
    }

    private static func rootBuildGradleKts() -> String {
        """
        plugins {
            id("com.android.application") version "8.5.2" apply false
            id("org.jetbrains.kotlin.android") version "1.9.24" apply false
        }
        """
    }

    private static func gradleProperties(compileSdk: Int) -> String {
        let suppress = compileSdk >= 35 ? "\nandroid.suppressUnsupportedCompileSdk=\(compileSdk)" : ""
        return """
        org.gradle.daemon=false
        org.gradle.jvmargs=-XX:ReservedCodeCacheSize=64m -XX:-UseCompressedClassPointers -XX:+UseCompressedOops -XX:+UseG1GC -XX:+UseStringDeduplication -XX:MaxRAMPercentage=80.0 -Dfile.encoding=UTF-8
        org.gradle.parallel=false
        org.gradle.workers.max=2
        org.gradle.native=false
        org.gradle.vfs.watch=false
        kotlin.daemon.enabled=false
        kotlin.compiler.execution.strategy=in-process
        android.useAndroidX=true
        android.nonTransitiveRClass=true\(suppress)
        """
    }

    private static func appBuildGradleKts(template: AndroidTemplateID, config: AndroidProjectConfig) -> String {
        let appID = config.applicationId
        let buildTools = config.buildToolsVersion ?? "35.0.1"
        let ndk = config.ndkVersion ?? "27.3.13750724"
        let cmake = config.cmakeVersion ?? "3.22.1"
        let ndkVersion = template.requiresNDK ? "\n    ndkVersion = \"\(ndk)\"" : ""
        let nativeDefault = template.requiresNDK ? """

                ndk {
                    abiFilters += listOf("arm64-v8a")
                }
                externalNativeBuild {
                    cmake {
                        cppFlags += "-std=c++17"
                        arguments += "-DANDROID_STL=c++_static"
                    }
                }
        """ : ""
        let nativeBuild = template.requiresNDK ? """

            externalNativeBuild {
                cmake {
                    path = file("src/main/cpp/CMakeLists.txt")
                    version = "\(cmake)"
                }
            }
        """ : ""
        let composeBuild = template == .kotlinCompose ? """

            buildFeatures {
                compose = true
            }
            composeOptions {
                kotlinCompilerExtensionVersion = "1.5.14"
            }
        """ : ""
        let releaseBuild = template == .kotlinViews ? """

            buildTypes {
                release {
                    isMinifyEnabled = false
                }
            }
        """ : ""
        let dependencies = template == .kotlinCompose ? """
            implementation(platform("androidx.compose:compose-bom:2024.06.00"))
            implementation("androidx.activity:activity-compose:1.9.0")
            implementation("androidx.compose.ui:ui")
            implementation("androidx.compose.material3:material3")
        """ : ""
        return """
        plugins {
            id("com.android.application")
            id("org.jetbrains.kotlin.android")
        }

        android {
            namespace = "\(appID)"
            compileSdk = \(config.compileSdk)
            buildToolsVersion = "\(buildTools)"\(ndkVersion)

            defaultConfig {
                applicationId = "\(appID)"
                minSdk = \(config.minSdk)
                targetSdk = \(config.targetSdk)
                versionCode = 1
                versionName = "1.0.0"\(nativeDefault)
            }
        \(releaseBuild)\(nativeBuild)\(composeBuild)
            compileOptions {
                sourceCompatibility = JavaVersion.VERSION_17
                targetCompatibility = JavaVersion.VERSION_17
            }
            kotlinOptions {
                jvmTarget = "17"
            }
        }

        dependencies {
        \(dependencies)
        }
        """
    }

    private static func manifestXML() -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <manifest xmlns:android="http://schemas.android.com/apk/res/android">
            <application
                android:allowBackup="true"
                android:label="@string/app_name">
                <activity
                    android:name=".MainActivity"
                    android:exported="true">
                    <intent-filter>
                        <action android:name="android.intent.action.MAIN" />
                        <category android:name="android.intent.category.LAUNCHER" />
                    </intent-filter>
                </activity>
            </application>
        </manifest>
        """
    }

    private static func stringsXML(appName: String) -> String {
        // Android 字符串资源先处理反斜线及引号，再处理 XML 元字符；外层引号保留首尾空格。
        let escaped = appName.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <resources>
            <string name="app_name">"\(escaped)"</string>
        </resources>
        """
    }

    private static func mainActivityViews(packageName: String, appName: String) -> String {
        """
        package \(packageName)

        import android.app.Activity
        import android.graphics.Color
        import android.os.Build
        import android.os.Bundle
        import android.widget.LinearLayout
        import android.widget.TextView

        class MainActivity : Activity() {
            override fun onCreate(savedInstanceState: Bundle?) {
                super.onCreate(savedInstanceState)
                val root = LinearLayout(this).apply {
                    orientation = LinearLayout.VERTICAL
                    setBackgroundColor(Color.parseColor("#0B1020"))
                    setPadding(48, 120, 48, 48)
                }
                val title = TextView(this).apply {
                    text = "\(kotlinString(appName))"
                    textSize = 24f
                    setTextColor(Color.parseColor("#38BDF8"))
                }
                val detail = TextView(this).apply {
                    text = buildString {
                        appendLine()
                        appendLine("安卓应用示例")
                        appendLine("设备：${Build.MANUFACTURER} ${Build.MODEL}")
                        appendLine("Android ${Build.VERSION.RELEASE}（API ${Build.VERSION.SDK_INT}）")
                        appendLine("Kotlin：${KotlinVersion.CURRENT}")
                    }
                    textSize = 15f
                    setTextColor(Color.parseColor("#E2E8F0"))
                }
                root.addView(title)
                root.addView(detail)
                setContentView(root)
            }
        }
        """
    }

    private static func mainActivityCompose(packageName: String, appName: String) -> String {
        """
        package \(packageName)

        import android.os.Bundle
        import androidx.activity.ComponentActivity
        import androidx.activity.compose.setContent
        import androidx.compose.foundation.layout.Arrangement
        import androidx.compose.foundation.layout.Column
        import androidx.compose.foundation.layout.fillMaxSize
        import androidx.compose.foundation.layout.padding
        import androidx.compose.material3.Button
        import androidx.compose.material3.MaterialTheme
        import androidx.compose.material3.Surface
        import androidx.compose.material3.Text
        import androidx.compose.runtime.getValue
        import androidx.compose.runtime.mutableIntStateOf
        import androidx.compose.runtime.remember
        import androidx.compose.runtime.setValue
        import androidx.compose.ui.Alignment
        import androidx.compose.ui.Modifier
        import androidx.compose.ui.unit.dp

        class MainActivity : ComponentActivity() {
            override fun onCreate(savedInstanceState: Bundle?) {
                super.onCreate(savedInstanceState)
                setContent {
                    MaterialTheme {
                        Surface(modifier = Modifier.fillMaxSize()) {
                            var count by remember { mutableIntStateOf(0) }
                            Column(
                                modifier = Modifier.fillMaxSize().padding(24.dp),
                                verticalArrangement = Arrangement.Center,
                                horizontalAlignment = Alignment.CenterHorizontally
                            ) {
                                Text(text = "\(kotlinString(appName))", style = MaterialTheme.typography.headlineMedium)
                                Text(text = "已点击 $count 次", modifier = Modifier.padding(vertical = 16.dp))
                                Button(onClick = { count++ }) {
                                    Text("加一")
                                }
                            }
                        }
                    }
                }
            }
        }
        """
    }

    private static func cmakeLists(libName: String) -> String {
        """
        cmake_minimum_required(VERSION 3.22.1)
        project("\(libName)" LANGUAGES CXX)
        add_library(\(libName) SHARED native-lib.cpp)
        find_library(log-lib log)
        target_link_options(\(libName) PRIVATE "-Wl,-z,max-page-size=16384")
        target_link_libraries(\(libName) ${log-lib})
        """
    }

    private static func nativeLibCPP(packageName: String) -> String {
        let jniPkg = packageName.replacingOccurrences(of: "_", with: "_1").replacingOccurrences(of: ".", with: "_")
        return """
        #include <android/log.h>
        #include <jni.h>
        #include <string>

        extern "C" JNIEXPORT jstring JNICALL
        Java_\(jniPkg)_MainActivity_nativeGreeting(JNIEnv *env, jobject /* this */) {
            std::string msg = "你好，来自 C++17 NDK（16KB 对齐）";
            __android_log_print(ANDROID_LOG_INFO, "AndroidNDK", "%s", msg.c_str());
            return env->NewStringUTF(msg.c_str());
        }
        """
    }

    private static func mainActivityNDK(packageName: String, appName: String, libName: String) -> String {
        """
        package \(packageName)

        import android.app.Activity
        import android.graphics.Color
        import android.os.Bundle
        import android.widget.LinearLayout
        import android.widget.TextView

        class MainActivity : Activity() {
            companion object {
                init {
                    System.loadLibrary("\(libName)")
                }
            }
            private external fun nativeGreeting(): String

            override fun onCreate(savedInstanceState: Bundle?) {
                super.onCreate(savedInstanceState)
                val root = LinearLayout(this).apply {
                    orientation = LinearLayout.VERTICAL
                    setBackgroundColor(Color.parseColor("#0B1020"))
                    setPadding(48, 120, 48, 48)
                }
                val title = TextView(this).apply {
                    text = "\(kotlinString(appName))"
                    textSize = 24f
                    setTextColor(Color.parseColor("#38BDF8"))
                }
                val body = TextView(this).apply {
                    text = "\\n" + nativeGreeting()
                    textSize = 16f
                    setTextColor(Color.parseColor("#34D399"))
                }
                root.addView(title)
                root.addView(body)
                setContentView(root)
            }
        }
        """
    }
}
