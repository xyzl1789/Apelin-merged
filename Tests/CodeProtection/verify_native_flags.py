#!/usr/bin/env python3
"""本机原生参数对照：只编译、链接、读符号，不签名运行、不打包安装。"""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def run(args):
    result = subprocess.run(args, cwd=ROOT, text=True, capture_output=True, timeout=60)
    if result.returncode:
        raise RuntimeError(f"{args[0]} 失败：{result.stderr or result.stdout}")
    return result.stdout


def symbols(path):
    return {line.split()[-1] for line in run(["nm", str(path)]).splitlines() if line.split()}


def main():
    build = ROOT / "build"
    build.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="code-protection-", dir=build) as temporary:
        work = Path(temporary).relative_to(ROOT)
        original_map, snapshot_map = work / "map.h", work / "snapshot-map.h"
        (ROOT / original_map).write_bytes(b"#define original_code_protection_probe mapped_code_protection_probe\n")
        (ROOT / snapshot_map).write_bytes((ROOT / original_map).read_bytes())
        (ROOT / original_map).write_bytes(b"#define original_code_protection_probe replaced_code_protection_probe\n")
        for arch in ("arm64", "arm64e"):
            obj, keep, drop = (work / f"{arch}-{name}" for name in ("main.o", "keep", "drop"))
            run(["clang", "-arch", arch, "-O0", "-fvisibility=hidden", "-c", "Tests/CodeProtection/Fixtures/Main.c", "-o", str(obj)])
            run(["clang", "-arch", arch, str(obj), "-o", str(keep)])
            run(["clang", "-arch", arch, "-Wl,-dead_strip", str(obj), "-o", str(drop)])
            assert "_unused_code_protection_probe" in symbols(keep), "对照缺少未用函数"
            assert "_unused_code_protection_probe" not in symbols(drop), "未用函数没有裁除"
            non, full = work / f"{arch}-non-global", work / f"{arch}-full"
            non.write_bytes((ROOT / keep).read_bytes())
            full.write_bytes((ROOT / keep).read_bytes())
            run(["strip", "-x", str(non)])
            run(["strip", str(full)])
            assert "_exported_code_protection_probe" in symbols(non), "非全量裁剪丢失导出符号"
            assert "_exported_code_protection_probe" not in symbols(full), "完整裁剪留下符号表条目"
            run(["clang++", "-arch", arch, "-x", "c++", "-std=c++17", "-fvisibility-inlines-hidden", "-c",
                 "Tests/CodeProtection/Fixtures/Main.c", "-o", str(work / f"{arch}-cxx.o")])
            mapped = work / f"{arch}-mapped.o"
            run(["clang", "-arch", arch, "-include", str(snapshot_map), "-c",
                 "Tests/CodeProtection/Fixtures/MapProbe.m", "-o", str(mapped)])
            names = symbols(mapped)
            assert "_mapped_code_protection_probe" in names, "固定映射头未影响目标符号"
            assert "_original_code_protection_probe" not in names, "原始符号未映射"
            assert "_replaced_code_protection_probe" not in names, "编译读取了被替换的原件"
            print(f"通过 {arch}：未用代码裁剪、导出符号裁剪对照、C++ 参数、固定映射头影响对象符号")
    print("未执行生成程序；这不替代 Swift 暂存器/构建流水线、插件加载、运行时符号查找及界面验收。")


if __name__ == "__main__":
    main()
