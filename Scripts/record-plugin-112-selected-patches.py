#!/usr/bin/env python3
"""记录本轮已审查的8—10项增量；不覆盖源码，不改变基础来源。"""
import difflib
import hashlib
import importlib.util
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("pinned", ROOT / "Scripts/import-pinned-plugin-source.py")
pinned = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pinned)
REFERENCE = "e62b0ca0fa0f0218a76eb42eef7b42d19dfba958"
ALLOWED = {
    "Apelin/Plugins/Native/PluginNativeExceptionGuard.h",
    "Apelin/Plugins/Native/PluginNativeExceptionGuard.m",
    "Apelin/Plugins/Native/PluginNativeExecutor.swift",
    "Apelin/Plugins/Native/PluginNativeSwizzle.swift",
    "Apelin/Plugins/Native/PluginNativeValues.swift",
    "Apelin/Plugins/Runtime/PluginJSContext.swift",
    "Apelin/Plugins/Runtime/PluginStore.swift",
    "Apelin/Plugins/Runtime/PluginRuntimeEngine.swift",
    "Apelin/Plugins/Runtime/PluginAppExecutorClient.swift",
    "Apelin/Plugins/Runtime/PluginHostClient.swift",
    "Apelin/Plugins/Runtime/PluginHostServer.swift",
    "Apelin/Plugins/Runtime/PluginNativeBridge.swift",
    "Apelind/Session/Plugin/PluginHostSupervisor.swift",
    "Apelin/Interface/Plugins/LurosPluginGlobalUIEngine.swift",
    "Apelin/Interface/Plugins/LurosPluginUISlotManager.swift",
    "Apelin/Interface/Plugins/LurosPluginWebPanelController.swift",
    "Apelin/Interface/Settings/Plugins/PluginsController.swift",
    "Packages/ApelinKit/Sources/ApelinProtocol/Operations/Plugins.swift",
}
patches = {}
for source, destination in pinned.FILES.items():
    before = pinned.adapted(pinned.source(source), source, include_selected_patches=False).decode()
    after = (ROOT / destination).read_text()
    if before == after:
        continue
    if destination not in ALLOWED:
        raise SystemExit("范围外文件变动，停止记录：" + destination)
    original, current = before.splitlines(keepends=True), after.splitlines(keepends=True)
    changes = []
    for group in difflib.SequenceMatcher(None, original, current, autojunk=False).get_grouped_opcodes(3):
        first, last = group[0], group[-1]
        old = "".join(original[first[1]:last[2]])
        new = "".join(current[first[3]:last[4]])
        before = pinned.replace_once(before, old, new, destination)
        changes.append({"before": old, "after": new})
    if before != after:
        raise SystemExit("补丁未完整还原：" + destination)
    patches[destination] = changes

record = {"referenceCommit": REFERENCE,
          "scope": "第 8—10 项、重连、控制目录、Apelin 插件宿主隔离、Agent/Executor 专用身份校验与桌宠后台动作。基础来源 93341227，保留专用通道身份与授权校验，非整套插件对齐或行为验收证明。", "files": patches}
(ROOT / "Scripts/plugin-112-selected-patches.json").write_text(json.dumps(record, ensure_ascii=False, indent=2) + "\n")
entries = []
for source, destination in pinned.FILES.items():
    raw = pinned.source(source)
    expected = pinned.adapted(raw, source)
    actual = (ROOT / destination).read_bytes()
    if expected != actual:
        raise SystemExit("叠加补丁重放不一致：" + destination)
    entry = {"source": source, "destination": destination,
             "sourceSHA256": hashlib.sha256(raw).hexdigest(),
             "adaptedSHA256": hashlib.sha256(expected).hexdigest(), "matchesAdaptedUpstream": True}
    if destination in patches:
        entry["selectedReferenceCommit"] = REFERENCE
        entry["hasSelectedFeatureAdaptations"] = True
    entries.append(entry)
manifest = {"commit": pinned.PIN, "selectedReferenceCommit": REFERENCE,
            "scope": record["scope"], "files": entries}
(ROOT / "Documents/Research/Plugin-Pinned-Source-Map.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
print(f"已记录{len(patches)}个文件的选定新版增量，20个基础来源文件可重放；未改写源码。")
