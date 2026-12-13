#!/usr/bin/env python3
"""只同步桌宠 1.1.2 新增设置的固定上游翻译，不重写其余目录内容。"""
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
BASELINE = "e62b0ca0fa0f0218a76eb42eef7b42d19dfba958"
KEYS = (
    "Show in Luros", "Interaction", "Interactive", "Pass-Through", "Lifecycle",
    "Tap Action", "Edge Docking", "Lock Position", "Behavior", "Appearance", "Store", "Bubble",
    "Frame Rate", "Idle Opacity", "Toggle Bubble", "Quick Menu", "Open Luros",
    "Dock / Undock", "Check for Updates", "No Pets Loaded", "Update · v%@",
    "Already installed at the latest version (v%@).", "Use This Pet", "Redownload",
)


def main():
    upstream = json.loads(subprocess.check_output([
        "git", "show", f"{BASELINE}:Luros/Resources/Localizable.xcstrings",
    ], cwd=ROOT))["strings"]
    path = ROOT / "Apelin/Resources/Localizable.xcstrings"
    text = path.read_text()
    catalog = json.loads(text)
    additions = {}
    replacements = {}
    for key in KEYS:
        entry = dict(upstream[key])
        if key in catalog["strings"]:
            current = catalog["strings"][key]
            if current.get("localizations") != entry["localizations"]:
                # 本轮逐字核查仅发现这一处旧德语差异；不允许顺带覆盖任何其他条目。
                allowed = json.loads(json.dumps(entry))
                if key == "Appearance":
                    allowed["localizations"]["de"]["stringUnit"]["value"] = "Darstellung"
                if key != "Appearance" or current != allowed:
                    raise SystemExit(f"已有翻译不同，请逐条审核而不是覆盖：{key}")
                replacements[key] = entry
                continue
            if current != entry:
                if current != {**entry, "extractionState": "manual"}:
                    raise SystemExit(f"已有元数据不同，未覆盖：{key}")
                replacements[key] = entry
        else:
            additions[key] = entry
    if not additions and not replacements:
        print("桌宠新增设置的固定上游翻译已同步，无需写入。")
        return
    marker = '  "strings" : {\n'
    if text.count(marker) != 1:
        raise SystemExit("目录格式已变，未写入。")
    updated = text
    if additions:
        block = json.dumps(additions, ensure_ascii=False, indent=2, separators=(",", " : "))
        inner = "\n".join("  " + line for line in block.splitlines()[1:-1])
        updated = updated.replace(marker, marker + inner + ",\n", 1)
    for key, entry in replacements.items():
        old = json.dumps({key: catalog["strings"][key]}, ensure_ascii=False, indent=2, separators=(",", " : "))
        new = json.dumps({key: entry}, ensure_ascii=False, indent=2, separators=(",", " : "))
        old = "\n".join("  " + line for line in old.splitlines()[1:-1])
        new = "\n".join("  " + line for line in new.splitlines()[1:-1])
        if updated.count(old) != 1:
            raise SystemExit(f"条目格式不同，未写入：{key}")
        updated = updated.replace(old, new, 1)
    expected = dict(catalog["strings"])
    expected.update(additions)
    expected.update(replacements)
    if json.loads(updated) != {**catalog, "strings": expected}:
        raise SystemExit("增量校验失败，未写入。")
    path.write_text(updated)
    print(f"新增 {len(additions)} 条、元数据对齐 {len(replacements)} 条桌宠翻译；其余条目逐字节保留。")


if __name__ == "__main__":
    main()
