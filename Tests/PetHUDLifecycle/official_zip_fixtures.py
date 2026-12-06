#!/usr/bin/env python3
"""用标准库生成已知内置 ID 的正反例，避免仅靠错误 ID 拒绝掩盖格式缺陷。"""
import copy
from pathlib import Path
import runpy
import struct
import sys
import zipfile


def generate(root):
    helpers = runpy.run_path(str(Path(__file__).with_name("zip_fixtures.py")))
    archive, encoded, png = (helpers[key] for key in ("archive", "encoded", "png"))
    manifest = copy.deepcopy(helpers["MANIFEST"])
    manifest["id"] = "builtin.cat"
    root.mkdir(parents=True, exist_ok=True)

    def save(name, entries=None, **kwargs):
        data = archive(entries or [("manifest.json", encoded(manifest), 0o100644, b""),
                                   ("sheet.png", png(), 0o100644, b"")], **kwargs)
        (root / (name + ".zip")).write_bytes(data)
        return data

    baseline = save("good-official-store")
    save("good-official-deflate", method=zipfile.ZIP_DEFLATED)
    save("good-official-descriptor", method=zipfile.ZIP_DEFLATED, descriptor=True)
    save("good-official-wrapper", [("pet/", b"", 0o40755, b""),
                                   ("pet/manifest.json", encoded(manifest), 0o100644, b""),
                                   ("pet/sheet.png", png(), 0o100644, b"")])
    for label, change in {
        "official-claim": lambda value: value.update(official=True),
        "unknown-id": lambda value: value.update(id="builtin.unknown"),
        "case-id": lambda value: value.update(id="Builtin.cat"),
        "frame-overflow": lambda value: value["states"]["idle"].update(frames=121),
        "frame-bool": lambda value: value["states"]["idle"].update(frames=True),
        "fps": lambda value: value.update(fps=1000),
        "sheet-traversal": lambda value: value["states"]["idle"].update(sheet="../sheet.png"),
        "no-idle": lambda value: value.update(states={"happy": {"sheet": "sheet.png"}}),
        "unknown-state": lambda value: value["states"].update(run={"sheet": "sheet.png"}),
    }.items():
        changed = copy.deepcopy(manifest)
        change(changed)
        save("bad-official-" + label, [("manifest.json", encoded(changed), 0o100644, b""),
                                       ("sheet.png", png(), 0o100644, b"")])
    raw = encoded(manifest)
    for label, entries in {
        "symlink": [("manifest.json", raw, 0o100644, b""), ("sheet.png", b"elsewhere", 0o120777, b"")],
        "fifo": [("manifest.json", raw, 0o100644, b""), ("sheet.png", b"x", 0o010600, b"")],
        "setuid": [("manifest.json", raw, 0o104644, b""), ("sheet.png", png(), 0o100644, b"")],
        "path": [("../manifest.json", raw, 0o100644, b""), ("../sheet.png", png(), 0o100644, b"")],
        "mixed-root": [("pet/manifest.json", raw, 0o100644, b""), ("sheet.png", png(), 0o100644, b"")],
        "extra": [("manifest.json", raw, 0o100644, b""), ("sheet.png", png(), 0o100644, b""), ("keep.txt", b"x", 0o100644, b"")],
        "case-alias": [("manifest.json", raw, 0o100644, b""), ("Manifest.json", raw, 0o100644, b"")],
        "broken-image": [("manifest.json", raw, 0o100644, b""), ("sheet.png", b"broken", 0o100644, b"")],
        "oversize-image": [("manifest.json", raw, 0o100644, b""), ("sheet.png", b"x" * (8 * 1024 * 1024 + 1), 0o100644, b"")],
        "pixels": [("manifest.json", raw, 0o100644, b""), ("sheet.png", png(4096, 1025), 0o100644, b"")],
        "zip64": [("manifest.json", raw, 0o100644, b"\x01\x00\x00\x00"), ("sheet.png", png(), 0o100644, b"")],
        "duplicate-key": [("manifest.json", raw.replace(b'"id":"builtin.cat"', b'"id":"builtin.girl","id":"builtin.cat"'), 0o100644, b""), ("sheet.png", png(), 0o100644, b"")],
        "escaped-key": [("manifest.json", raw.replace(b'"id":"builtin.cat"', b'"\\u0069d":"builtin.girl","id":"builtin.cat"'), 0o100644, b""), ("sheet.png", png(), 0o100644, b"")],
    }.items():
        save("bad-official-" + label, entries, method=zipfile.ZIP_DEFLATED)
    central = baseline.index(b"PK\x01\x02")
    end = baseline.rindex(b"PK\x05\x06")
    for label, offset, fmt, value in (("crc", central + 16, "I", 123),
                                     ("expanded", central + 24, "I", 0xffffffff),
                                     ("offset", central + 42, "I", 1),
                                     ("disk", end + 4, "H", 1),
                                     ("encrypted", 6, "H", 1)):
        data = bytearray(baseline)
        struct.pack_into("<" + fmt, data, offset, value)
        (root / ("bad-official-header-" + label + ".zip")).write_bytes(data)
    (root / "bad-official-truncated.zip").write_bytes(baseline[:-1])
    print(f"已生成 {len(list(root.glob('*.zip')))} 份官方已知ID的独立正反例。")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("用法：official_zip_fixtures.py 项目临时夹具目录")
    generate(Path(sys.argv[1]))
