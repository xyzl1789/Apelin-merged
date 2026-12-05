#!/usr/bin/env python3
"""检查生产分支模板和原生 IR 参数；不执行 Swift 引擎、目标程序或安装包。"""
from pathlib import Path
import re
import subprocess
import tempfile
import textwrap

ROOT = Path(__file__).resolve().parents[2]
ENGINE = ROOT / "Packages/ApelinKit/Sources/ApelinBuild/Pipeline/ObfuscationIRControlFlow.swift"


def run(arguments):
    result = subprocess.run(arguments, cwd=ROOT, text=True, capture_output=True, timeout=60)
    if result.returncode:
        raise RuntimeError(f"{arguments[0]} 失败：{result.stderr or result.stdout}")
    return result.stdout


def production_fragment(binding):
    source = ENGINE.read_text(encoding="utf-8")
    fragment = source.split(f'let {binding} = """\n', 1)[1].split('\n            """', 1)[0]
    fragment = textwrap.dedent(fragment)
    for name, value in {"value": "%apelin.obf.0.v.1", "opaque": "@apelin.obf.0.state",
                        "name": "apelin.obf.0.edge.1", "target": "join"}.items():
        fragment = fragment.replace("\\(" + name + ")", value)
    assert "\\(" not in fragment, "生产模板增加了尚未覆盖的插值"
    return fragment


def main():
    build = ROOT / "build"
    build.mkdir(exist_ok=True)
    fragment = textwrap.indent(production_fragment("replacement"), "  ")
    decoy = textwrap.indent(production_fragment("decoy"), "  ")
    ir = f"""define i32 @probe(i32 %a, i32 %b) {{
entry:
  br label %left
left:
  %sum = add i32 %a, %b
{fragment}
apelin.obf.0.edge.1:
{decoy}
join:
  %p = phi i32 [ %sum, %left ], [ %sum, %apelin.obf.0.edge.1 ]
  ret i32 %p
}}
@apelin.obf.0.state = private global i32 37, align 4
"""
    with tempfile.TemporaryDirectory(prefix="ir-protection-", dir=build) as temporary:
        work = Path(temporary).relative_to(ROOT)
        module = work / "probe.ll"
        (ROOT / module).write_text(ir, encoding="utf-8")
        for arch in ("arm64", "arm64e"):
            for level in ("0", "2"):
                assembly = work / f"{arch}-O{level}.s"
                arguments = ["clang", "-target", f"{arch}-apple-ios16.0", "-arch", arch, "-O" + level, "-Wno-override-module",
                             "-Xclang", "-disable-llvm-passes", "-x", "ir"]
                run(arguments + ["-c", str(module), "-o", str(work / f"{arch}-O{level}.o")])
                run(arguments + ["-S", str(module), "-o", str(assembly)])
                text = (ROOT / assembly).read_text()
                loads = len(re.findall(r"^\s*(?:ldr|ldur)\b", text, re.M))
                conditional = len(re.findall(r"^\s*(?:cbnz|cbz|tbz|tbnz|b\.[a-z]+)\b", text, re.M))
                assert loads >= 2, "两次独立易失读未出现在生成汇编中"
                assert conditional > 0, "不透明条件被后端消去"
                print(f"模板通过 {arch} O{level}：易失读 {loads} 处，条件分支 {conditional} 处（不代表抵抗逆向的强度保证）")
            for extension, language in (("c", "c"), ("cpp", "c++"), ("m", "objective-c"), ("mm", "objective-c++")):
                source = work / f"input.{extension}"
                output = work / f"{arch}-{extension}.ll"
                (ROOT / source).write_text("unsigned probe(unsigned a, unsigned b) { return a + b; }\n", encoding="utf-8")
                run(["clang", "-target", f"{arch}-apple-ios16.0", "-arch", arch, "-O0", "-x", language, "-S", "-emit-llvm", str(source), "-o", str(output)])
                run(["clang", "-target", f"{arch}-apple-ios16.0", "-arch", arch, "-O0", "-Xclang", "-disable-llvm-passes", "-x", "ir", "-c", str(output),
                     "-o", str(work / f"{arch}-{extension}.o")])
            print(f"参数通过 {arch}：C、C++、Objective-C、Objective-C++ 的 IR 输出和后端重编译")
    print("这是生产模板／编译参数探针，不代表 Swift 改写器、完整流水线或生成程序的行为已验收。")


if __name__ == "__main__":
    main()
