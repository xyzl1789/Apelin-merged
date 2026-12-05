#!/usr/bin/env python3
"""运行严格配置模式和审批摘要回归；源码约束不等于 Swift/界面已执行。"""
from copy import deepcopy
from pathlib import Path
import json
import re
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Documents/Schemas/Tools"))
import apelin_schema as schema


class ProtectionSchema(unittest.TestCase):
    def setUp(self):
        self.project = schema.load_json(ROOT / "Documents/Schemas/Fixtures/project/valid/cli.json")

    def options(self, values):
        self.project["configurations"]["Release"]["obfuscation"] = values

    def test_four_supported_members_and_reflection_levels(self):
        for level in ["full", "without-names", "none"]:
            self.options(dict(deadStrip=True, hideInlines=True, stripAll=True, swiftReflection=level))
            self.assertEqual(schema.validate_project(self.project), [])

    def test_wrong_types_unknown_and_unimplemented_members_fail(self):
        for values in [dict(deadStrip="true"), dict(stripAll=1), dict(swiftReflection="hidden"),
                       dict(autoObjCRename="true"), dict(cxxObfusheader="true"), dict(clangPassPlugins="plugin.dylib")]:
            self.options(values)
            self.assertTrue(schema.validate_project(self.project), values)

    def test_full_strip_requires_an_actual_non_global_step(self):
        self.options(dict(stripAll=True))
        for steps in [
            [s for s in self.project["build"]["steps"] if s["type"] != "strip"],
            [dict(s, style="debug") if s["type"] == "strip" else s for s in self.project["build"]["steps"]],
        ]:
            changed = deepcopy(self.project)
            changed["build"]["steps"] = steps
            errors = schema.validate_project(changed)
            self.assertTrue(any("stripAll" in error and "non-global" in error for error in errors), errors)

    def test_full_strip_does_not_apply_to_a_tweak(self):
        project = schema.load_json(ROOT / "Documents/Schemas/Fixtures/project/valid/tweak.json")
        project["configurations"]["Release"]["obfuscation"] = dict(stripAll=True)
        errors = schema.validate_project(project)
        self.assertTrue(any("stripAll" in error for error in errors), errors)

    def test_each_option_changes_only_build_approval(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "Packaging").mkdir()
            (root / "Packaging/Tool.entitlements").write_text("<plist/>", encoding="utf-8")
            before_build = schema.canonical_json(schema.build_description(self.project, root))
            before_packaging = schema.canonical_json(schema.packaging_description(self.project, root))
            for values in [dict(deadStrip=True), dict(hideInlines=True), dict(stripAll=True),
                           dict(bogusControlFlow=True), dict(instructionSubstitution=True),
                           dict(autoObjCRename=True), dict(stringEncryption=True), dict(cxxObfusheader=True),
                           dict(objcExclude=["performSecretAction:"]),
                           dict(swiftReflection="without-names"), dict(swiftReflection="none")]:
                self.options(values)
                self.assertNotEqual(schema.canonical_json(schema.build_description(self.project, root)), before_build)
                self.assertEqual(schema.canonical_json(schema.packaging_description(self.project, root)), before_packaging)

    def test_ir_options_are_strict_booleans_in_both_configurations(self):
        for configuration in ("Debug", "Release"):
            for key in ("bogusControlFlow", "instructionSubstitution", "stringEncryption", "cxxObfusheader"):
                for value in (True, False):
                    self.project["configurations"][configuration]["obfuscation"] = {key: value}
                    self.assertEqual(schema.validate_project(self.project), [])
                for value in ("true", 1, None, [], {}):
                    self.project["configurations"][configuration]["obfuscation"] = {key: value}
                    self.assertTrue(schema.validate_project(self.project), (configuration, key, value))
                self.project["configurations"][configuration].pop("obfuscation")

    def test_auto_rename_types_exclusions_and_configuration_isolation(self):
        for configuration in ("Debug", "Release"):
            self.project["configurations"][configuration]["obfuscation"] = dict(
                autoObjCRename=True, objcExclude=["SecretManager", "performSecret:withValue:"])
            self.assertEqual(schema.validate_project(self.project), [])
            for invalid in ("true", 1, None, [], {}):
                self.project["configurations"][configuration]["obfuscation"] = dict(autoObjCRename=invalid)
                self.assertTrue(schema.validate_project(self.project), (configuration, invalid))
            self.project["configurations"][configuration].pop("obfuscation")
        for invalid in (["same", "same"], ["A"] * 257, ["x" * 256], ["bad name"], ["bad\n"], ["bad\r"], ["bad\x00"], ["../x"], [False], "SecretManager"):
            self.options(dict(objcExclude=invalid))
            self.assertTrue(schema.validate_project(self.project), invalid)

    def test_auto_rename_rejects_manual_map_and_source_generating_steps(self):
        self.options(dict(autoObjCRename=True, objcHeaderMap="Protection/Map.h"))
        self.assertTrue(any("叠加" in error for error in schema.validate_project(self.project)))
        self.options(dict(autoObjCRename=True))
        self.project["build"]["steps"].insert(0, dict(type="script", id="generate", interpreter="sh", file="Scripts/generate.sh", requiresApproval=True))
        self.assertTrue(any("构建脚本" in error for error in schema.validate_project(self.project)))

    def test_auto_rename_rejects_unscanned_raw_preprocessor_flags(self):
        for field in ("cFlags", "cxxFlags"):
            for flag in ("-I../Outside", "-FFrameworks", "-includeExternal.h", "-DNAME=SecretManager", "-Xclang", "-fmodules", "-Wp,-Ioutside"):
                project = deepcopy(self.project)
                project["configurations"]["Release"]["obfuscation"] = dict(autoObjCRename=True)
                project["configurations"]["Release"][field] = [flag]
                self.assertTrue(any("原始编译标志" in e for e in schema.validate_project(project)), (field, flag))
        self.options(dict(autoObjCRename=True))
        self.project["configurations"]["Release"]["defines"] = dict(LOOKUP_CLASS='"SecretManager"')
        self.assertEqual(schema.validate_project(self.project), [])
        self.project["build"]["steps"][0]["flags"] = ["-I../Outside"]
        self.assertTrue(any("原始编译标志" in e for e in schema.validate_project(self.project)))

    def test_embedded_schema_matches_exactly(self):
        text = (ROOT / "Packages/ApelinKit/Sources/ApelinProject/JSON/EmbeddedSchemas.swift").read_text()
        embedded = text.split('static let project = #"""\n', 1)[1].split('\n"""#', 1)[0]
        expected = (ROOT / "Documents/Schemas/apelin-project.schema.json").read_text().rstrip("\n")
        self.assertEqual(embedded, expected)


class ExternalProtectionSchema(unittest.TestCase):
    def setUp(self):
        self.project = schema.load_json(ROOT / "Documents/Schemas/Fixtures/project/valid/cli.json")
        self.project["products"][0].pop("entitlements", None)

    def options(self, values, name="Release"):
        self.project["configurations"][name]["obfuscation"] = values

    def test_supported_file_fields_are_bounded_unique_relative_paths(self):
        self.options(dict(objcHeaderMap="Protection/Map.h", clangPassPlugins=["Protection/clang.dylib"],
                          swiftPassPlugins=["Protection/swift.dylib"]))
        self.assertEqual(schema.validate_project(self.project), [])
        for options in [dict(objcHeaderMap="/tmp/map.h"), dict(objcHeaderMap="../map.h"),
                        dict(objcHeaderMap=""), dict(clangPassPlugins=["a.dylib"] * 2),
                        dict(clangPassPlugins=[f"{n}.dylib" for n in range(9)]),
                        dict(swiftPassPlugins=[False]), dict(swiftPassPlugins="plugin.dylib")]:
            self.options(options)
            self.assertTrue(schema.validate_project(self.project), options)

    def test_each_file_byte_change_changes_only_build_approval(self):
        for key in ("objcHeaderMap", "clangPassPlugins", "swiftPassPlugins"):
            for configuration in ("Debug", "Release"):
                with self.subTest(key=key, configuration=configuration), tempfile.TemporaryDirectory() as temporary:
                    root = Path(temporary)
                    path = "input.h" if key == "objcHeaderMap" else "input.dylib"
                    file = root / path
                    file.write_bytes(b"first")
                    self.project["configurations"]["Debug"].pop("obfuscation", None)
                    self.project["configurations"]["Release"].pop("obfuscation", None)
                    self.options({key: path if key == "objcHeaderMap" else [path]}, configuration)
                    before = schema.build_description(self.project, root)
                    packaging = schema.packaging_description(self.project, root)
                    file.write_bytes(b"second")
                    after = schema.build_description(self.project, root)
                    self.assertEqual(before["project"], after["project"])
                    self.assertNotEqual(before["files"][path], after["files"][path])
                    self.assertNotEqual(schema.digest_of(before), schema.digest_of(after))
                    self.assertEqual(packaging, schema.packaging_description(self.project, root))

    def test_missing_files_and_directories_block_approval(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            for path in ("missing.h", "folder.h"):
                if path == "folder.h":
                    (root / path).mkdir()
                self.options(dict(objcHeaderMap=path))
                with self.assertRaises((ValueError, OSError)):
                    schema.build_description(self.project, root)

    def test_links_inside_and_outside_and_linked_parents_are_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary)
            root = base / "project"
            root.mkdir()
            (root / "real").mkdir()
            (root / "real/map.h").write_bytes(b"inside")
            (base / "outside.h").write_bytes(b"outside")
            (root / "inside.h").symlink_to(root / "real/map.h")
            (root / "outside.h").symlink_to(base / "outside.h")
            (root / "linked").symlink_to(root / "real", target_is_directory=True)
            for path in ("inside.h", "outside.h", "linked/map.h"):
                with self.subTest(path=path), self.assertRaises((ValueError, OSError)):
                    schema.read_protection_input(root, path)
            self.assertEqual(schema.read_protection_input(root, "real/map.h"), b"inside")

    def test_size_limit_and_noncanonical_names_are_refused(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "map.h").write_bytes(b"1234")
            self.assertEqual(schema.read_protection_input(root, "map.h", 4), b"1234")
            with self.assertRaises(ValueError):
                schema.read_protection_input(root, "map.h", 3)
            for path in ("", "/map.h", "./map.h", "a/../map.h", "a//map.h", "map.h\x00"):
                with self.subTest(path=path), self.assertRaises((ValueError, OSError)):
                    schema.read_protection_input(root, path)

    def test_mutation_during_read_is_not_approved(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            file = root / "map.h"
            file.write_bytes(b"original")
            real_read = schema.os.read
            changed = False

            def mutate(descriptor, count):
                nonlocal changed
                data = real_read(descriptor, count)
                if not changed:
                    changed = True
                    file.write_bytes(b"replaced with different size")
                return data

            with mock.patch.object(schema.os, "read", side_effect=mutate), self.assertRaises(ValueError):
                schema.read_protection_input(root, "map.h")


class ProtectionSourceContract(unittest.TestCase):
    """只核对源码边界；不宣称运行了配置写入或实际构建。"""
    def test_manual_ui_operation_is_not_an_agent_permission(self):
        policy = (ROOT / "Apelind/Session/CallerPolicy.swift").read_text()
        self.assertNotIn(".projectConfigureObfuscation", policy)
        op = (ROOT / "Packages/ApelinKit/Sources/ApelinProtocol/AppOperation.swift").read_text()
        self.assertIn("case .projectConfigureObfuscation: ProjectConfigureObfuscationRequest.self", op)

    def test_all_compile_kinds_share_protection_identity(self):
        pipeline = (ROOT / "Packages/ApelinKit/Sources/ApelinBuild/Pipeline/BuildPipeline.swift").read_text()
        self.assertEqual(pipeline.count("BasicProtection.swiftFlags(configuration.obfuscation)"), 2)
        self.assertEqual(pipeline.count("BasicProtection.cxxFlags(configuration.obfuscation)"), 2)
        self.assertIn("BasicProtection.cacheValue(configuration.obfuscation)", pipeline)
        self.assertIn("BasicProtection.stripFlags(configuration.obfuscation, productType: product.type, style: style)", pipeline)
        self.assertIn("BasicProtection.linkFlags(configuration.obfuscation, usesSwift: usesSwift)", pipeline)

    def test_protection_snapshots_precede_steps_and_all_compilers_use_them(self):
        pipeline = (ROOT / "Packages/ApelinKit/Sources/ApelinBuild/Pipeline/BuildPipeline.swift").read_text()
        self.assertEqual(pipeline.count("private var protectionInputs = StagedProtectionInputs()"), 1)
        self.assertLess(pipeline.index("StagedProtectionInputs.prepare(inputs)"), pipeline.index("for step in project.build.steps"))
        self.assertEqual(pipeline.count("argv += protectionInputs.swiftFlags"), 2)
        self.assertEqual(pipeline.count("argv += protectionInputs.clangFlags(for: source.language)"), 1)
        self.assertIn('("protectionInputs", protectionInputs.cacheValue)', pipeline)
        staged = (ROOT / "Packages/ApelinKit/Sources/ApelinBuild/Pipeline/StagedProtectionInputs.swift").read_text()
        self.assertIn("inputs.checkedFiles?[reference.path] == digest", staged)
        self.assertIn("ProtectionFiles.read(reference", staged)
        self.assertIn("if language.isObjC, let objcHeaderMap", staged)
        self.assertNotIn("dlopen(", staged)
        self.assertNotIn("try?", staged)
        self.assertIn("parts.allSatisfy", staged)

    def test_external_protection_has_no_partial_cache_or_version_guess(self):
        pipeline = (ROOT / "Packages/ApelinKit/Sources/ApelinBuild/Pipeline/BuildPipeline.swift").read_text()
        self.assertIn("cache.allowsReuse = protectionInputs.allowsCacheReuse && !BasicProtection.randomizesBuild(configuration.obfuscation)", pipeline)
        cache = (ROOT / "Packages/ApelinKit/Sources/ApelinBuild/Pipeline/BuildCache.swift").read_text()
        self.assertEqual(cache.count("guard allowsReuse else"), 2)
        check = (ROOT / "Packages/ApelinKit/Sources/ApelinProject/Project/ProjectCheck.swift").read_text()
        self.assertIn("supportsSwiftPassPlugins(version: toolchain?.swiftRequirements?.version)", check)
        files = (ROOT / "Packages/ApelinKit/Sources/ApelinProject/Project/ProtectionFiles.swift").read_text()
        self.assertIn("openat(directory", files)
        self.assertIn("O_NOFOLLOW", files)
        export = (ROOT / "Packages/ApelinKit/Sources/ApelinProject/Project/XcodeProject.swift").read_text()
        self.assertLess(export.index("ProtectionFiles.references(options).isEmpty"), export.index("try builder.copySupport()"))

    def test_ir_frontends_backend_cache_and_export_cannot_silently_bypass(self):
        pipeline = (ROOT / "Packages/ApelinKit/Sources/ApelinBuild/Pipeline/BuildPipeline.swift").read_text()
        self.assertEqual(pipeline.count('rewritesIR ? "-emit-ir" : "-c"'), 2)
        self.assertEqual(pipeline.count('try compileRewrittenIR(irFile, object: object, arch: arch)'), 3)
        self.assertIn('"-S", "-emit-llvm", source.path, "-o", irFile', pipeline)
        backend = pipeline.split("private func compileRewrittenIR(", 1)[1].split("private var architectures", 1)[0]
        self.assertIn("try execute(tool(\"clang\")", backend)
        self.assertIn("BasicProtection.irRecompileFlags(configuration.obfuscation)", backend)
        self.assertNotIn("try?", backend)
        self.assertLess(backend.index("ObfuscationIRControlFlow.rewrite"), backend.index("try execute"))
        self.assertEqual(backend.count("if cancellation.isCancelled"), 2)
        export = (ROOT / "Packages/ApelinKit/Sources/ApelinProject/Project/XcodeProject.swift").read_text()
        self.assertLess(export.index("!BasicProtection.rewritesIR(options)"), export.index("try builder.copySupport()"))
        engine = (ROOT / "Packages/ApelinKit/Sources/ApelinBuild/Pipeline/ObfuscationIRControlFlow.swift").read_text()
        self.assertIn('while text.contains("apelin.obf.', engine)
        self.assertIn("guard let incoming = duplicateIncoming", engine)
        self.assertIn("nextAttribute", engine)
        self.assertIn("removingMemoryAttributes", engine)
        self.assertIn('\\(value).peer = load volatile', engine)
        self.assertIn('\\(value).decoy = load volatile', engine)
        self.assertIn("attributes[String(token)]", engine)
        for refused in ("naked", "invoke", "musttail", "indirectbr", "callbr", "llvm.coro."):
            self.assertIn(refused, engine)

    def test_auto_rename_one_project_map_precedes_all_steps_and_only_reaches_objc(self):
        pipeline = (ROOT / "Packages/ApelinKit/Sources/ApelinBuild/Pipeline/BuildPipeline.swift").read_text()
        self.assertEqual(pipeline.count("StagedObjCRename.prepare("), 1)
        self.assertLess(pipeline.index("StagedObjCRename.prepare("), pipeline.index("for step in project.build.steps"))
        self.assertIn("if source.language.isObjC, let objcRename", pipeline)
        self.assertEqual(pipeline.count('["-include", objcRename.headerPath]'), 1)
        self.assertLess(pipeline.index("try objcRename?.verifyInputs"), pipeline.index("let products = try collect()"))
        self.assertIn("BasicProtection.randomizesBuild(configuration.obfuscation)", pipeline)

    def test_auto_rename_scan_cannot_ignore_incomplete_exclusions_or_export(self):
        staged = (ROOT / "Packages/ApelinKit/Sources/ApelinBuild/Pipeline/StagedObjCRename.swift").read_text()
        self.assertNotIn("try?", staged)
        for required in ("ProtectionFiles.read", "maximumByteCount:", "verifyInputs", "current.isSubset", "snapshots", "0o400", "PropertyListSerialization", "JSONSerialization", "hasSwift", "allowSDKAliases", "CanonicalPath.isCanonical(target, inside: real)"):
            self.assertIn(required, staged)
        self.assertIn('if case .script', staged)
        self.assertIn('options?.objcHeaderMap == nil', staged)
        export = (ROOT / "Packages/ApelinKit/Sources/ApelinProject/Project/XcodeProject.swift").read_text()
        self.assertLess(export.index("options?.autoObjCRename != true"), export.index("try builder.copySupport()"))
        engine = (ROOT / "Packages/ApelinKit/Sources/ApelinBuild/Pipeline/ObjCAutoRename.swift").read_text()
        self.assertNotIn("NSRegularExpression", engine)
        self.assertIn("out.protocols.formIntersection(adopted)", engine)
        self.assertIn('"mutableCopy"', engine)
        self.assertIn('"alloc"', engine)
        self.assertIn('"#define \\($0.key) \\($0.value)"', engine)
        self.assertIn("while !occupied.insert(replacement).inserted", engine)
        self.assertIn('Token(kind: .literal, text: "")', engine)

    def test_string_encryption_failures_stop_before_backend_and_never_add_ctor(self):
        pipeline = (ROOT / "Packages/ApelinKit/Sources/ApelinBuild/Pipeline/BuildPipeline.swift").read_text()
        backend = pipeline.split("private func compileRewrittenIR(", 1)[1].split("private var architectures", 1)[0]
        self.assertIn("if let failure = stringReport.failure", backend)
        self.assertLess(backend.index("throw BuildFailure"), backend.index("try execute"))
        engine = (ROOT / "Packages/ApelinKit/Sources/ApelinBuild/Pipeline/StringObfuscation.swift").read_text()
        self.assertNotIn("@llvm.global_ctors =", engine)
        self.assertNotIn('i16 0x', engine)
        for required in ("cmpxchg ptr", "load atomic i8", "store atomic i8 2", "injectDecryptCalls", "failure:",
                         "protected.formUnion(globalIdentifiers(in: rhs))"):
            self.assertIn(required, engine)

    def test_every_manual_option_exists_in_ui_writer_and_disk_readback(self):
        expected = {"deadStrip", "stripAll", "hideInlines", "swiftReflection", "autoObjCRename",
                    "stringEncryption", "bogusControlFlow", "instructionSubstitution", "cxxObfusheader"}
        ui = (ROOT / "Apelin/Interface/Projects/Distribution/ProjectObfuscationController.swift").read_text()
        writer = (ROOT / "Packages/ApelinKit/Sources/ApelinProject/Project/ProjectMetadata+Obfuscation.swift").read_text()
        reader = (ROOT / "Apelin/Interface/Projects/Distribution/ProjectDistributionController.swift").read_text()
        def names(text, pattern):
            match = re.search(pattern, text)
            self.assertIsNotNone(match)
            return set(re.findall(r'"([A-Za-z]+)"', match[1]))
        self.assertEqual(names(ui, r'optionNames = \[([^\n]+)\]'), expected)
        self.assertEqual(names(writer, r'let allowed: Set<String> = \[([^\n]+)\]'), expected)
        self.assertEqual(names(reader, r'for key in \[([^\n]+)\]'), expected - {"swiftReflection"})
        self.assertIn('options["swiftReflection"] = reflection != "full"', reader)
        for key in ("autoObjCRename", "bogusControlFlow", "instructionSubstitution"):
            self.assertEqual(ui.count('case "' + key + '":'), 2, key)
        self.assertIn('member == "autoObjCRename" && (!usesObjC || usesSwift)', writer)

    def test_ui_keeps_write_in_flight_and_reads_disk_state_back(self):
        ui = (ROOT / "Apelin/Interface/Projects/Distribution/ProjectObfuscationController.swift").read_text()
        reload = ui.split("func reload()", 1)[1].split("private func readBack", 1)[0]
        self.assertLess(reload.index("guard !writing"), reload.index("task?.cancel()"))
        write = ui.split("func write(_ name:", 1)[1]
        self.assertLess(write.index("projectConfigureObfuscation("), write.index("try await readBack()"))
        self.assertIn("navigationItem.rightBarButtonItem?.isEnabled = !busy", ui)
        self.assertIn("cell.accessibilityValue = value.isOn", ui)

    def test_write_validates_and_digests_before_atomic_replace(self):
        writer = (ROOT / "Packages/ApelinKit/Sources/ApelinProject/Project/ProjectMetadata+Obfuscation.swift").read_text()
        self.assertLess(writer.index("ProjectValidation.load(bytes)"), writer.index("file.replace("))
        self.assertLess(writer.index("ApprovalDigests.compute(candidateDocument"), writer.index("file.replace("))
        self.assertIn("CanonicalPath.resolve", writer)
        self.assertIn("ProjectManifestFile.lock.lock()", writer)
        self.assertNotIn("try? ApprovalDigests", writer)


if __name__ == "__main__":
    unittest.main()
