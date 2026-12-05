#!/usr/bin/env python3
"""独立用 Python 标准 ZIP/PNG 编码器生成夹具，原生测试直接调用生产解析器。"""
import copy
import io
import json
from pathlib import Path
import struct
import sys
import zipfile
import zlib


def png(width=32, height=16):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    scan = b"\0" + b"\x80\x40\x20\xff" * width
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(scan * height)) + chunk(b"IEND", b""))


MANIFEST = {"id": "xyzl.test", "name": "测试角色", "version": "1.0", "author": "测试作者",
            "localizedNames": {"zh-Hans": "中文角色"}, "description": "本地测试",
            "frameWidth": 16, "frameHeight": 16, "fps": 9, "filter": "nearest",
            "states": {"idle": {"sheet": "sheet.png", "frames": 2}}}


def encoded(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()


def archive(entries=None, method=zipfile.ZIP_STORED, descriptor=False, comment=b""):
    class Unseekable(io.BytesIO):
        def seekable(self):
            return False
        def seek(self, *args):
            raise io.UnsupportedOperation()
    output = Unseekable() if descriptor else io.BytesIO()
    with zipfile.ZipFile(output, "w", compression=method) as bundle:
        bundle.comment = comment
        for name, data, mode, extra in entries or [("manifest.json", encoded(MANIFEST), 0o100644, b""),
                                                  ("sheet.png", png(), 0o100644, b"")]:
            entry = zipfile.ZipInfo(name, date_time=(2026, 12, 4, 0, 0, 0))
            entry.create_system = 3
            entry.external_attr = mode << 16
            entry.compress_type = method
            entry.extra = extra
            bundle.writestr(entry, data)
    return output.getvalue()


def fixture(root, name, data):
    (root / (name + ".zip")).write_bytes(data)


def manifest_case(root, name, change=None, value=None, raw=None, files=None):
    manifest = copy.deepcopy(MANIFEST)
    if change:
        change(manifest)
    if value is not None:
        manifest = value
    entries = [("manifest.json", raw if raw is not None else encoded(manifest), 0o100644, b""),
               ("sheet.png", png(), 0o100644, b"")]
    if files is not None:
        entries = files
    fixture(root, name, archive(entries))


def generate(root):
    root.mkdir(parents=True, exist_ok=True)
    good = archive()
    for name, data in {
        "good-store": good, "good-deflate": archive(method=zipfile.ZIP_DEFLATED),
        "good-descriptor": archive(method=zipfile.ZIP_DEFLATED, descriptor=True),
        "good-comment": archive(comment=b"ordinary zip comment"),
        "good-wrapper": archive([("pet/", b"", 0o40755, b""),
                                  ("pet/manifest.json", encoded(MANIFEST), 0o100644, b""),
                                  ("pet/sheet.png", png(), 0o100644, b"")]),
        "good-wrapper-no-directory": archive([("pet/manifest.json", encoded(MANIFEST), 0o100644, b""),
                                               ("pet/sheet.png", png(), 0o100644, b"")]),
        "good-timestamp-extra": archive([("manifest.json", encoded(MANIFEST), 0o100644, b"UT\x05\x00\x01\x00\x00\x00\x00"),
                                           ("sheet.png", png(), 0o100644, b"")]),
    }.items():
        fixture(root, name, data)
    manifest_case(root, "good-default-frame-size", lambda m: [m.pop(k) for k in ("frameWidth", "frameHeight", "fps")])
    manifest_case(root, "good-state-overrides", lambda m: m["states"]["idle"].update(frameWidth=16, frameHeight=16, fps=4))
    manifest_case(root, "good-all-states", lambda m: m["states"].update({key: {"sheet": "sheet.png"} for key in
                  ("thinking", "typing", "happy", "sad", "sleeping", "tool_use", "waiting_tool", "needs_input", "retrying", "peek_left", "peek_right")}))
    for key in ("id", "name", "version", "states"):
        manifest_case(root, "bad-missing-" + key, lambda m, k=key: m.pop(k))
    for index, value in enumerate(("builtin.cat", "Builtin.whale", "builtin.unknown", "", "../escape", ".hidden", "a/b", "a\\b", "a..b", "a\0b", "猫", "a" * 129, 1, True, None)):
        manifest_case(root, f"bad-id-{index}", lambda m, v=value: m.update(id=v))
    for key in ("name", "version", "author", "description", "localizedNames", "localizedDescriptions", "filter"):
        manifest_case(root, "bad-type-" + key, lambda m, k=key: m.update({k: True}))
    manifest_case(root, "bad-unknown-field", lambda m: m.update(script="run"))
    manifest_case(root, "bad-empty-name", lambda m: m.update(name=" \t"))
    manifest_case(root, "bad-long-description", lambda m: m.update(description="x" * 4097))
    manifest_case(root, "bad-localized-alias", lambda m: m.update(localizedNames={"zh_Hans": "一", "zh-hans": "二"}))
    manifest_case(root, "bad-null-optional", lambda m: m.update(fps=None))
    for key in ("frameWidth", "frameHeight", "frames", "fps"):
        for index, value in enumerate((True, "16", 0, -1, 1000, None)):
            manifest_case(root, f"bad-state-{key}-{index}", lambda m, k=key, v=value: m["states"]["idle"].update({k: v}))
    manifest_case(root, "bad-fractional-frames", lambda m: m["states"]["idle"].update(frames=1.5))
    manifest_case(root, "bad-fractional-width", lambda m: m.update(frameWidth=16.5))
    manifest_case(root, "bad-state-too-many-frames", lambda m: m["states"]["idle"].update(frames=3))
    manifest_case(root, "bad-state-too-tall", lambda m: m["states"]["idle"].update(frameHeight=32))
    manifest_case(root, "bad-unknown-state", lambda m: m["states"].update(run={"sheet": "sheet.png"}))
    manifest_case(root, "bad-state-type", lambda m: m["states"].update(idle=1))
    manifest_case(root, "bad-state-unknown-field", lambda m: m["states"]["idle"].update(callback="exec"))
    manifest_case(root, "bad-no-idle", lambda m: m.update(states={"thinking": {"sheet": "sheet.png"}}))
    for index, name in enumerate(("../sheet.png", "a/sheet.png", "a\\sheet.png", ".sheet.png", "sheet.gif", "manifest.json", "SHEET.png")):
        manifest_case(root, f"bad-sheet-name-{index}", lambda m, n=name: m["states"]["idle"].update(sheet=n))
    raw = encoded(MANIFEST)
    for name, data in {
        "duplicate-key": raw.replace(b'"id":"xyzl.test"', b'"id":"ignored","id":"xyzl.test"'),
        "escaped-duplicate-key": raw.replace(b'"id":"xyzl.test"', b'"\\u0069d":"ignored","id":"xyzl.test"'),
        "duplicate-state-key": raw.replace(b'"frames":2', b'"frames":1,"frames":2'),
        "array": b"[]", "null": b"null", "trailing": raw + b"junk", "invalid-utf8": b"\xff",
        "depth": b'{"states":' * 10 + b"{}" + b"}" * 10,
        "oversize": b" " * 65537,
    }.items():
        manifest_case(root, "bad-json-" + name, raw=data)
    for name, entries in {
        "traversal": [("../manifest.json", raw, 0o100644, b""), ("../sheet.png", png(), 0o100644, b"")],
        "absolute": [("/manifest.json", raw, 0o100644, b"")],
        "backslash": [("x\\manifest.json", raw, 0o100644, b"")],
        "mixed-root": [("manifest.json", raw, 0o100644, b""), ("pet/sheet.png", png(), 0o100644, b"")],
        "two-roots": [("one/manifest.json", raw, 0o100644, b""), ("two/sheet.png", png(), 0o100644, b"")],
        "nested": [("one/two/manifest.json", raw, 0o100644, b"")],
        "symlink": [("manifest.json", raw, 0o100644, b""), ("sheet.png", b"outside", 0o120777, b"")],
        "fifo": [("manifest.json", raw, 0o100644, b""), ("sheet.png", b"x", 0o010600, b"")],
        "setuid": [("manifest.json", raw, 0o104644, b""), ("sheet.png", png(), 0o100644, b"")],
        "extra-file": [("manifest.json", raw, 0o100644, b""), ("sheet.png", png(), 0o100644, b""), ("extra.txt", b"x", 0o100644, b"")],
        "case-alias": [("manifest.json", raw, 0o100644, b""), ("Manifest.json", raw, 0o100644, b"")],
        "broken-image": [("manifest.json", raw, 0o100644, b""), ("sheet.png", b"not an image", 0o100644, b"")],
        "zip64-extra": [("manifest.json", raw, 0o100644, b"\x01\x00\x00\x00")],
        "unicode-extra": [("manifest.json", raw, 0o100644, b"up\x01\x00\x01")],
        "unknown-extra": [("manifest.json", raw, 0o100644, b"xx\x00\x00")],
        "image-byte-bomb": [("manifest.json", raw, 0o100644, b""), ("sheet.png", b"x" * (8 * 1024 * 1024 + 1), 0o100644, b"")],
    }.items():
        fixture(root, "bad-zip-" + name, archive(entries, zipfile.ZIP_DEFLATED))
    for label, width, height in (("dimension", 4097, 16), ("pixels", 4096, 1025), ("default-frames", 2048, 16)):
        entries = [("manifest.json", raw, 0o100644, b""), ("sheet.png", png(width, height), 0o100644, b"")]
        if label == "default-frames":
            m = copy.deepcopy(MANIFEST)
            del m["states"]["idle"]["frames"]
            entries[0] = ("manifest.json", encoded(m), 0o100644, b"")
        fixture(root, "bad-image-" + label, archive(entries, zipfile.ZIP_DEFLATED))
    m = copy.deepcopy(MANIFEST)
    m.update(frameWidth=512, frameHeight=512)
    m["states"] = {key: {"sheet": "sheet.png", "frames": 8} for key in ("idle", "happy", "sad", "typing", "thinking")}
    fixture(root, "bad-frame-total-pixels", archive([("manifest.json", encoded(m), 0o100644, b""), ("sheet.png", png(4096, 1024), 0o100644, b"")], zipfile.ZIP_DEFLATED))
    for name, count in (("file-count", 18),):
        fixture(root, "bad-zip-" + name, archive([(f"file{index}.png", b"x", 0o100644, b"") for index in range(count)]))
    budget = copy.deepcopy(MANIFEST)
    budget["states"] = {key: {"sheet": f"sheet{index}.png", "frames": 1, "frameWidth": 8, "frameHeight": 8}
                        for index, key in enumerate(("idle", "happy", "sad", "typing", "thinking"))}
    padded = png() + b"\0" * (7 * 1024 * 1024)
    fixture(root, "bad-total-bytes", archive([("manifest.json", encoded(budget), 0o100644, b"")]
            + [(f"sheet{index}.png", padded, 0o100644, b"") for index in range(5)], zipfile.ZIP_DEFLATED))
    budget["states"] = {key: {"sheet": f"sheet{index}.png", "frames": 1, "frameWidth": 8, "frameHeight": 8}
                        for index, key in enumerate(("idle", "happy", "sad"))}
    fixture(root, "bad-total-image-pixels", archive([("manifest.json", encoded(budget), 0o100644, b"")]
            + [(f"sheet{index}.png", png(2048, 2048), 0o100644, b"") for index in range(3)], zipfile.ZIP_DEFLATED))
    central = good.index(b"PK\x01\x02")
    end = good.rindex(b"PK\x05\x06")
    patches = {"encryption": (6, "H", 1), "method": (8, "H", 12), "local-crc": (14, "I", 123),
               "local-size": (22, "I", 1), "central-crc": (central + 16, "I", 1),
               "central-size": (central + 24, "I", 0xffffffff), "central-offset": (central + 42, "I", 1),
               "disk": (end + 4, "H", 1), "entries": (end + 10, "H", 19), "directory-size": (end + 12, "I", 0xffffffff),
               "zip64": (central + 6, "H", 45), "name-nul": (30, "B", 0), "central-name": (central + 46, "B", ord("X"))}
    for label, (offset, fmt, value) in patches.items():
        patched = bytearray(good)
        struct.pack_into("<" + fmt, patched, offset, value)
        fixture(root, "bad-header-" + label, patched)
    compressed = bytearray(archive(method=zipfile.ZIP_DEFLATED))
    compressed[30 + len("manifest.json")] ^= 0xff
    fixture(root, "bad-deflate-corruption", compressed)
    for index, cut in enumerate((0, 1, 21, len(good) - 1, len(good) - 22, central + 12)):
        fixture(root, f"bad-truncated-{index}", good[:cut])
    fixture(root, "bad-prefix", b"MZ" + good)
    fixture(root, "bad-suffix", good + b"junk")
    print(f"独立生成 {len(list(root.glob('*.zip')))} 份 ZIP/清单/图像夹具。")


def verify(root):
    raw = encoded(MANIFEST)
    for path in root.glob("*/export.zip"):
        with zipfile.ZipFile(path) as bundle:
            assert bundle.testzip() is None
            assert bundle.namelist() == ["manifest.json", "sheet.png"]
            assert bundle.read("manifest.json") == raw
            assert bundle.read("sheet.png") == png()
            assert all(item.compress_type == zipfile.ZIP_STORED and item.external_attr >> 16 == 0o100644 for item in bundle.infolist())
    assert len(list(root.glob("*/export.zip"))) == 2
    print("两架构导出 ZIP 已由 Python 独立回读，内容和普通文件权限一致。")


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[1] not in ("generate", "verify"):
        raise SystemExit("用法：zip_fixtures.py generate|verify 项目测试临时目录")
    {"generate": generate, "verify": verify}[sys.argv[1]](Path(sys.argv[2]))
