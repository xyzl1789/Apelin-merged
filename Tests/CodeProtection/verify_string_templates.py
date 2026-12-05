#!/usr/bin/env python3
"""抽取生产字符串解密 IR 模板交给 Clang；不运行 Swift 改写器或生成的程序。"""
from pathlib import Path
import json
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
ENGINE = ROOT / "Packages/ApelinKit/Sources/ApelinBuild/Pipeline/StringObfuscation.swift"


def render(literal, bindings):
    """先隔离 Swift 插值，再解码字符串；未知插值必须失败，不能用测试替身掩盖。"""
    for index, key in enumerate(bindings):
        literal = literal.replace("\\(" + key + ")", "{{binding" + str(index) + "}}")
    assert "\\(" not in literal, f"模板增加了未覆盖的插值：{literal}"
    decoded = json.loads(literal)
    for index, value in enumerate(bindings.values()):
        decoded = decoded.replace("{{binding" + str(index) + "}}", str(value))
    return decoded


def array_lines(source, bindings):
    result = []
    for line in source.splitlines():
        line = line.strip().removesuffix(",")
        if line.startswith('"'):
            result.append(render(line, bindings))
    assert result, "没有读到生产模板"
    return result


def production_module():
    source = ENGINE.read_text(encoding="utf-8")
    helper = source.split("private static func decryptFunction(", 1)[1]
    header = helper.split("        lines += [", 1)[1].split("        for (entryIndex", 1)[0]
    byte_loop = helper.split("            case .bytes:", 2)[2].split("            case .words:", 1)[0]
    word_loop = helper.split("            case .words:", 2)[2].split("\n        lines += [", 1)[0]
    footer = helper.rsplit("        lines += [", 1)[1].split("        return lines", 1)[0]
    common = {"local": "apelin.string.", "name": "@decode", "stateName": "@state"}
    lines = [
        '@bytes = private global [6 x i8] c"\\32\\3F\\36\\36\\35\\00", align 1',
        '@bytekey = private constant [5 x i8] c"\\5A\\5A\\5A\\5A\\5A", align 1',
        '@words = private global [4 x i16] [i16 8810, i16 8779, i16 8707, i16 0], align 2',
        '@wordkey = private constant [3 x i16] [i16 8738, i16 8738, i16 8738], align 2',
        '@state = internal global i8 0, align 1',
        'define ptr @read() {',
        'entry:',
        '  call void @decode()',
        '  ret ptr @bytes',
        '}',
    ]
    lines += array_lines(header, common)
    for index, loop in enumerate((byte_loop, word_loop)):
        bindings = dict(common, **{
            "entryIndex": index,
            "loop": f"apelin.string.loop.{index}",
            "body": f"apelin.string.body.{index}",
            "done": f"apelin.string.done.{index}",
            "previous": "apelin.string.decode" if index == 0 else "apelin.string.done.0",
            "entry.encryptedLength": 5 if index == 0 else 3,
            "entry.key.count": 5,
            "entry.keyName": "@bytekey" if index == 0 else "@wordkey",
            "entry.name": "@bytes" if index == 0 else "@words",
            "entry.length": 6 if index == 0 else 4,
            "keyCount": 3,
        })
        branch = re.search(r'lines\.append\(("  br label [^\n]+)\)', helper)
        assert branch, "没有读到解密循环入口"
        lines.append(render(branch[1], bindings))
        lines += array_lines(loop, bindings)
    lines += array_lines(footer, common)
    return "\n".join(lines) + "\n"


def check_frontend(arch, level):
    result = subprocess.run(
        ["clang", "-arch", arch, "-target", f"{arch}-apple-ios16.0", "-x", "c",
         "-O" + level, "-S", "-emit-llvm", "-o", "-", "-"],
        input='extern void sink(const char *); void probe(void) { sink("hello-protection"); }\n',
        cwd=ROOT, capture_output=True, text=True, timeout=60)
    if result.returncode:
        raise RuntimeError(result.stderr or result.stdout)
    for raw in result.stdout.splitlines():
        if raw.startswith("@") and 'c"' in raw:
            pattern = re.search(r'private static let bytePattern = #"([^\n]+)"#', ENGINE.read_text(encoding="utf-8"))
            assert pattern and re.match(pattern[1], raw), "真实 Clang 字符串声明不再匹配生产解析器"
            assert "section" not in raw, "默认 C 字符串形状发生变化，须重新审查"
            return
    raise AssertionError("前端未产生预期字符串")


def main():
    build = ROOT / "build"
    build.mkdir(exist_ok=True)
    module = production_module()
    assert "cmpxchg ptr @state" in module
    assert "store atomic i8 2" in module
    assert "i16 0x" not in module
    assert "llvm.global_ctors" not in module
    with tempfile.TemporaryDirectory(prefix="string-ir-", dir=build) as directory:
        work = Path(directory).relative_to(ROOT)
        path = work / "probe.ll"
        (ROOT / path).write_text(module, encoding="utf-8")
        for arch in ("arm64", "arm64e"):
            for level in ("0", "2"):
                check_frontend(arch, level)
                command = ["clang", "-arch", arch, "-target", f"{arch}-apple-ios16.0",
                           "-O" + level, "-Wno-override-module", "-Xclang", "-disable-llvm-passes",
                           "-x", "ir", "-c", str(path), "-o", str(work / f"{arch}-O{level}.o")]
                result = subprocess.run(command, cwd=ROOT, text=True, capture_output=True, timeout=60)
                if result.returncode:
                    raise RuntimeError(result.stderr or result.stdout)
                print(f"字符串解密模板通过 {arch} O{level}：含字节、UTF-16、原子一次性状态与两段循环")
    print("仅验证生产模板的 Clang 后端可接受性，不代表 Swift 引擎、并发语义或完整流水线通过。")


if __name__ == "__main__":
    main()
