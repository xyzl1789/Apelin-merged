#!/usr/bin/env python3
"""Android-only 源码契约检查；不代替 Swift 类型检查、Gradle 构建或真机验收。"""
from pathlib import Path
import json
import plistlib
import unittest

ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return (ROOT / path).read_text(encoding="utf-8")


class AndroidIntegrationContract(unittest.TestCase):
    def test_apk_stays_a_separate_wire_format(self):
        source = read("Packages/ApelinKit/Sources/ApelinProtocol/Operations/Build.swift")
        self.assertIn('static let apkFormat = "apk"', source)
        self.assertIn('format == BuildArtifact.apkFormat', source)
        project = read("Apelin/Interface/Projects/ProjectBuildMethod.swift")
        self.assertIn('kind == "android"', project)
        self.assertIn('stringValue == "gradle"', project)

    def test_signing_is_verified_before_artifact_registration(self):
        source = read("Packages/ApelinKit/Sources/ApelinBuild/Pipeline/AndroidGradleBuild.swift")
        self.assertLess(source.index('guard verify.succeeded'), source.index('ArtifactStore(store: store).save(record)'))
        self.assertIn('guard verifiedBytes == bytes', source)
        self.assertIn('packageID: metadata.packageID', source)
        self.assertIn('packageVersion: metadata.versionName', source)
        self.assertIn('format: BuildArtifact.apkFormat', source)

    def test_signing_keychain_does_not_expand_git_access(self):
        group = "wiki.qaq.apelin.android-signing"
        for worker in ("apelin-build", "apelin-environment"):
            with (ROOT / f"Packaging/Workers/{worker}.entitlements").open("rb") as handle:
                entitlements = plistlib.load(handle)
            self.assertIn(group, entitlements.get("keychain-access-groups", []))
        with (ROOT / "Packaging/Workers/apelin-build.entitlements").open("rb") as handle:
            entitlements = plistlib.load(handle)
        self.assertFalse(any("git" in value.lower() for value in entitlements.get("keychain-access-groups", [])))
        secret = read("Packages/ApelinKit/Sources/ApelinCore/AndroidSigningSecretStore.swift")
        self.assertIn("kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly", secret)

    def test_android_task_references_keep_unknown_records(self):
        tasks = read("Apelin/Interface/Settings/Environment/AndroidEnvironmentTasks.swift")
        self.assertIn("PreservedList<AndroidEnvironmentTask>", tasks)
        self.assertIn("guard canWrite else", tasks)
        page = read("Apelin/Interface/Settings/Environment/AndroidEnvironmentController.swift")
        self.assertIn("work: remembered.progressWork", page)
        self.assertIn("running.append(item)", page)

    def test_qemu_and_kernarium_catalog_match_import_ui(self):
        catalog = read("Packages/ApelinToolchain/Sources/ApelinToolchain/AndroidCatalog.swift")
        preview = read("Apelin/Interface/Projects/Android/AndroidLocalPreviewController.swift")
        for component in ("android-vm-qemu-ios", "android-vm-lineage-arm64", "android-vm-kernarium-ios17", "android-vm-kernarium-lineage24"):
            self.assertIn(f'id: "{component}"', catalog)
            self.assertIn(f'"{component}"', preview)
        self.assertNotIn("local-runtime-kernarium", catalog)
        self.assertIn('localRuntimePresetIDs = ["android-vm-qemu-ios", "android-vm-lineage-arm64"]', catalog)

    def test_runtime_ports_and_os_gate_match_preview(self):
        runtime = read("Packages/ApelinKit/Sources/ApelinEnvironment/Android/AndroidLocalRuntimeService.swift")
        environment = read("Packages/ApelinKit/Sources/ApelinCore/AndroidToolEnvironment.swift")
        surface = read("Apelin/Interface/Projects/Android/AndroidSurfaceViewportView.swift")
        preview = read("Apelin/Interface/Projects/Android/AndroidLocalPreviewController.swift")
        self.assertIn('"-vnc", "127.0.0.1:0"', runtime)
        self.assertIn('"--vnc-port", "5900"', runtime)
        self.assertIn('qemuVirtioNetworkDeviceArgument = "virtio-net-pci,netdev=net0,romfile="', runtime)
        self.assertIn('static let qemuKeymapText = """', runtime)
        self.assertIn("static func prepareQEMUKeymap(at qemuRoot: URL) throws", runtime)
        self.assertIn('qemuRoot.appendingPathComponent("share/qemu", isDirectory: true).path', runtime)
        self.assertIn("guard waitForVNCListener(pid: pid, backend: backend) else", runtime)
        self.assertIn("static func isLoopbackPortListening(port: UInt16) -> Bool", runtime)
        self.assertIn("private var expandedPanelBottomConstraint: NSLayoutConstraint?", preview)
        self.assertIn("expandedPanelBottomConstraint = pBottomConstraint", preview)
        self.assertIn("expandedPanelBottomConstraint?.isActive = logExpanded", preview)
        self.assertIn('adbPort: Int = 15555', runtime)
        self.assertIn('host: "127.0.0.1", port: 5900', surface)
        self.assertIn("memoryRSSBytes: state.pid.flatMap { residentMemoryBytes(pid: $0) }", runtime)
        self.assertIn("resolveWXJITDylib()", runtime)
        self.assertIn("Applications/Apelin.app/Frameworks/libwx_jit.dylib", environment)
        self.assertIn("operatingSystemVersion.majorVersion >= 17", runtime)

    def test_qemu_tcg_uses_split_wx_for_ios_jit(self):
        runtime = read("Packages/ApelinKit/Sources/ApelinEnvironment/Android/AndroidLocalRuntimeService.swift")
        self.assertIn('qemuTCGAcceleratorArgument = "tcg,tb-size=256,thread=multi,split-wx=on"', runtime)
        self.assertIn('"-accel", Self.qemuTCGAcceleratorArgument', runtime)
        self.assertNotIn('"-accel", "tcg,tb-size=256,thread=multi"', runtime)

    def test_vnc_input_and_memory_are_bounded(self):
        source = read("Apelin/Interface/Projects/Android/AndroidSurfaceViewportView.swift")
        self.assertIn("width * height <= 16_777_216", source)
        self.assertIn("guard len <= 1_048_576", source)
        self.assertIn("sendQueue.async", source)
        self.assertIn("sockFD == fd", source)
        self.assertIn("SO_SNDTIMEO", source)

    def test_android_configuration_does_not_offer_bootstrap_targets(self):
        source = read("Apelin/Interface/Projects/Distribution/ProjectDistributionController.swift")
        self.assertIn("isIPA || method == .android", source)
        self.assertIn("selectedConfiguration == .debug ? nil : .distribution", source)
        preview = read("Apelin/Interface/Projects/Android/AndroidLocalPreviewController.swift")
        self.assertNotIn("bootstrap: .roothide", preview)

    def test_distribution_apk_actions_use_verified_outputs(self):
        root = "Apelin/Interface/Projects/Distribution/"
        project = read(root + "ProjectDistributionController.swift")
        build = read(root + "DistributionBuildController.swift")
        install = read(root + "AndroidDistribution.swift")
        packages = read(root + "DistributionPackages.swift")
        for page in (project, build):
            self.assertIn("AndroidDistribution.install(", page)
        self.assertIn("newestAPKs(projectID: project.id)", project)
        self.assertIn("record.projectID == projectID && record.isAPK", packages)
        self.assertIn("verifiedAPK(id: artifactID, digest: digest)", install)
        self.assertIn("androidInstallAPK(serial: serial, apkPath: path)", install)
        self.assertIn("androidKeystoreCreate(", project)
        self.assertNotIn(".signing.json", project)
        self.assertIn("androidSetDefaults(buildPerformanceProfile:", project)

    def test_distribution_editing_and_logs_are_scoped(self):
        root = "Apelin/Interface/Projects/Distribution/"
        project = read(root + "ProjectDistributionController.swift")
        build = read(root + "DistributionBuildController.swift")
        self.assertIn("dataSource.allowsEditing = true", project)
        self.assertIn("case .package? = dataSource.itemIdentifier", project)
        self.assertIn("performsFirstActionWithFullSwipe = false", project)
        self.assertIn("queue.pending", build)
        self.assertIn("queue.markSucceeded(target.rawValue)", build)
        self.assertIn("Share Full Log", build)
        self.assertNotIn("logLines = []", build)
        self.assertNotIn("liveLog", build)
        self.assertIn("BuildResourceSampler()", build)
        self.assertIn("BuildWorkflowLogCell", build)

    def test_android_sources_do_not_couple_to_live_activities(self):
        paths = [*ROOT.glob("Apelin/Interface/Projects/Android/*.swift"), *ROOT.glob("Apelin/Interface/Settings/Environment/Android*.swift")]
        for path in paths:
            source = path.read_text()
            for token in ("ActivityKit", "ChatWidgetPublisher", "PetHUDMirrorPublisher", ".requestBackground"):
                self.assertNotIn(token, source, str(path.relative_to(ROOT)))

    def test_host_routes_every_android_wire_operation(self):
        protocol = read("Packages/ApelinKit/Sources/ApelinProtocol/AppOperation.swift")
        handler = read("Apelind/Dispatch/EnvironmentHandler.swift")
        worker = read("Packages/ApelinKit/Sources/ApelinEnvironment/EnvironmentWorker.swift")
        names = [line.strip().split()[1] for line in protocol.splitlines() if line.strip().startswith("case android")]
        self.assertEqual(len(names), 16)
        for name in names:
            self.assertIn("." + name, handler, name)
            self.assertIn("case ." + name + ":", worker, name)

    def test_gradle_launches_java_with_real_performance_budget(self):
        build = read("Packages/ApelinKit/Sources/ApelinBuild/Pipeline/AndroidGradleBuild.swift")
        self.assertIn("savedPerformanceProfile(dataFolder:", build)
        self.assertIn("-Dorg.gradle.jvmargs=", build)
        self.assertIn("org.gradle.launcher.GradleMain", build)
        self.assertIn("runtime.gradleLauncherJar.path", build)
        self.assertIn("explicitHeapMB: inputs.project.config.maxHeapMB", build)
        self.assertNotIn("ProcessInfo.processInfo.environment", build)
        self.assertNotIn("executable: runtime.gradleBin.path", build)

    def test_android_jit_is_packaged_and_not_loaded_in_app(self):
        package = read("Scripts/package-deb.sh")
        self.assertIn("Shared/AndroidRuntimeShim/wx_jit.c", package)
        self.assertLess(package.index("-dynamiclib"), package.index('embedded=("$installed_app/Frameworks"'))
        environment = read("Packages/ApelinKit/Sources/ApelinCore/AndroidToolEnvironment.swift")
        self.assertIn('"DYLD_INSERT_LIBRARIES": shim', environment)
        self.assertIn("Applications/Apelin.app/Frameworks/libwx_jit.dylib", environment)
        self.assertNotIn("ProcessInfo.processInfo.environment", environment)
        signer = read("Packages/ApelinToolchain/Sources/ApelinToolchain/MachO.swift")
        self.assertIn("dynamicCodesigning: Bool = false", signer)
        self.assertIn('entitlements.merge(["dynamic-codesigning"])', signer)

    def test_linux_executor_sources_tests_and_entitlements_are_complete(self):
        base = ROOT / "Tools/LurosLinuxExec"
        makefile = (base / "Makefile").read_text()
        for source in ("elf_loader.c", "fast_trampoline.c", "trap.c", "syscalls.c", "vfs.c", "net_epoll.c", "binder_client.c", "display_bridge.c", "x18_emu.c", "entry.S", "binderd.c"):
            self.assertTrue((base / "src" / source).is_file(), source)
        for test in ("01_raw_asm.S", "02_bionic_hello.c", "03_native_bench.c", "04_bionic_threads.cpp", "05_vfs_proc_test.c", "06_net_epoll_test.c", "07_child_helper.c", "07_fork_exec_scm_test.c", "08_binder_ipc_test.c", "09_signals_ashmem_props_test.c", "10_mini_adbd_test.c", "11_android15_scs_bench.c", "12_android15_gui_demo.c"):
            self.assertTrue((base / "tests" / test).is_file(), test)
            self.assertIn(test, makefile)
        with (base / "entitlements.plist").open("rb") as handle:
            entitlements = plistlib.load(handle)
        self.assertTrue(entitlements.get("com.apple.private.skip-library-validation"))

    def test_android_jit_shim_is_excluded_from_host_targets(self):
        project = read("Apelin.xcodeproj/project.pbxproj")
        shared = project.split("/* Begin PBXFileSystemSynchronizedBuildFileExceptionSet section */", 1)[1].split("/* End PBXFileSystemSynchronizedBuildFileExceptionSet section */", 1)[0]
        self.assertEqual(shared.count("AndroidRuntimeShim/wx_jit.c"), 2)

    def test_android_strings_have_all_shipped_languages(self):
        catalog = json.loads(read("Apelin/Resources/Localizable.xcstrings"))["strings"]
        languages = ("ar", "de", "es", "fr", "it", "ja", "ko", "pt-BR", "ru", "vi", "zh-Hans", "zh-Hant")
        for key in ("Android", "Downloading NDK", "Run on This iPhone (Android 15)", "Devices & Local Runtime", "Verify %lld installed component(s)"):
            for language in languages:
                self.assertIn(language, catalog[key]["localizations"], (key, language))


if __name__ == "__main__":
    unittest.main()
