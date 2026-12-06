#!/usr/bin/env python3
"""只在本次项目临时目录生成普通/官方角色合成包，不读取真实角色。"""
import copy
import importlib.util
from pathlib import Path
import sys

spec = importlib.util.spec_from_file_location("pet_zip_fixtures", Path(__file__).with_name("zip_fixtures.py"))
source = importlib.util.module_from_spec(spec)
spec.loader.exec_module(source)
root = Path(sys.argv[1])
root.mkdir(parents=True, exist_ok=True)
(root / "normal.zip").write_bytes(source.archive())
for name, fps in (("official.zip", 9), ("official-next.zip", 10)):
    manifest = copy.deepcopy(source.MANIFEST)
    manifest.update(id="builtin.cat", fps=fps)
    (root / name).write_bytes(source.archive([
        ("manifest.json", source.encoded(manifest), 0o100644, b""),
        ("sheet.png", source.png(), 0o100644, b""),
    ]))
