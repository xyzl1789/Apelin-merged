#!/usr/bin/env python3
"""Fail on a read of saved data that one bad entry can turn into a loss.

Two shapes took users' data (issues #33 and the audit after #34):

1. A read — a decode, a file's bytes, a stored item — with a bare `try` inside a closure that walks a list — files in
   a folder, records in an array — passed to `map`, `compactMap`,
   `flatMap` or `forEach`. One entry that does not decode throws out of the
   whole walk: every chat vanished because one chat file was cut short.
   Catch per entry (`try?`, or `do`/`catch` that sets the entry aside).

2. A decode with `try?` whose failure falls back to an empty value, `?? []`,
   `?? [:]` or `?? SomeType()`. The empty value is what the next save writes,
   over every good entry: one toolchain record a version could not read
   unregistered all of them. Read lists with `PreservedList`, and set a file
   that does not read aside with `UnreadableFile` (both in ApelinCore).

3. 多行 guard 解码失败后直接返回空数组、空字典或新状态，以及不抛错的自定义解码器。
   这两种写法同样可能让下一次保存覆盖原数据；必须保留坏条目或隔离原始字节。

A line, or the line above it, carrying `// persisted-read: <why>` passes:
for data that is never written back from what was read, say so there.

Usage: check-persisted-reads.py <root>

Exit 0 clean, 65 when a read of either shape is found.
"""

import os
import re
import sys

SKIP_DIRS = {".git", ".build", ".swiftpm", "build", "DerivedData", "node_modules", ".claude", "Tests", "Vendor"}
SKIP_PATHS = ("Packages/Runestone/",)
SOURCE_ROOTS = ("Apelin", "Apelind", "Workers", "Shared", "Widgets", "Packages")

DECODE = re.compile(r"\b(?:decode|JSONFile\.read)\s*\(")
# What a walk reads per entry: a decode, the bytes of a file, a stored item.
READ = re.compile(r"\b(?:decode|JSONFile\.read|load|credential|record)\s*\(|Data\(contentsOf:")
BARE_TRY = re.compile(r"\btry(?![?!])\b")
WALK = re.compile(r"\.(?:compactMap|map|flatMap|forEach)\s*(?:\([^)]*\))?\s*\{")
EMPTY_FALLBACK = re.compile(r"\?\?\s*(?:\[\]|\[:\]|[A-Z][A-Za-z0-9_]*\(\s*\))")
ALLOW = "persisted-read:"
# 不跨过 else 分支；多行 guard 解码失败后返回空值同样会丢失保存数据。
_GUARDED = r"(?:(?!\belse\b)[^{}])*"
GUARD_EMPTY = re.compile(
    rf"\bguard\b{_GUARDED}\btry\?{_GUARDED}\bdecode\s*\({_GUARDED}"
    r"\belse\s*\{\s*return\s*(?:\[\s*:?\s*\]|\.init\(\)|[A-Z]\w*\(\))\s*;?\s*\}"
)
SILENT_INIT = re.compile(r"\binit\s*\(\s*from\s+\w+\s*:\s*(?:any\s+)?Decoder\s*\)\s*\{")


def code_only(text):
    """隐去注释和字符串，保留换行及位置以定位跨行解码。"""
    tokens = re.compile(
        r'/\*.*?\*/|//[^\n]*|(?P<hashes>\#*)(?:""".*?"""|"(?:[^"\\\n]|\\.)*")(?P=hashes)',
        re.S,
    )
    return tokens.sub(lambda match: "".join("\n" if char == "\n" else " " for char in match.group()), text)


def check(path, relative):
    problems = []
    with open(path, encoding="utf-8") as handle:
        raw = handle.read()
    lines = raw.split("\n")
    code = code_only(raw)
    for pattern, message in (
        (GUARD_EMPTY, "保存文件解码失败后返回空值；应使用 PreservedList 或 UnreadableFile.setAside 保留原数据"),
        (SILENT_INIT, "不抛错的解码器可能静默丢弃坏条目；应使用可保留原条目的 PreservedList"),
    ):
        for match in pattern.finditer(code):
            first = code.count("\n", 0, match.start()) + 1
            last = code.count("\n", 0, match.end()) + 1
            if not any(ALLOW in line for line in lines[max(0, first - 2):last]):
                problems.append((first, message))
    depth = 0
    walks = []  # depths at which a walking closure opened
    previous = ""
    # 原有逐行规则也使用去注释、去字符串后的文本，避免示例和多行字符串误报。
    code_lines = code.split("\n")
    for number, (raw, code) in enumerate(zip(lines, code_lines), 1):
        allowed = ALLOW in raw or ALLOW in previous
        previous = raw
        # the braces that open a walk's closure on this line
        walk_braces = {match.end() - 1 for match in WALK.finditer(code)}
        inside_walk = bool(walks) or bool(walk_braces)
        if not allowed:
            if READ.search(code) and BARE_TRY.search(code) and inside_walk:
                problems.append((number, "a bare `try` read inside a walk over a list: one bad entry throws out every one"))
            if DECODE.search(code) and "try?" in code and EMPTY_FALLBACK.search(code):
                problems.append((number, "a `try?` decode that falls back to empty: the next save writes the empty value over the file"))
        for index, character in enumerate(code):
            if character == "{":
                depth += 1
                if index in walk_braces:
                    walks.append(depth)
            elif character == "}":
                while walks and walks[-1] >= depth:
                    walks.pop()
                depth -= 1
    return [(relative, number, message) for number, message in problems]


def main():
    if len(sys.argv) != 2:
        print(__doc__.strip().splitlines()[-3], file=sys.stderr)
        return 64
    root = os.path.abspath(sys.argv[1])
    found = []
    for top in SOURCE_ROOTS:
        for directory, names, files in os.walk(os.path.join(root, top)):
            names[:] = [name for name in names if name not in SKIP_DIRS]
            for name in files:
                if not name.endswith(".swift"):
                    continue
                path = os.path.join(directory, name)
                relative = os.path.relpath(path, root)
                if relative.startswith(SKIP_PATHS):
                    continue
                found += check(path, relative)
    for relative, number, message in found:
        print(f"{relative}:{number}: {message}", file=sys.stderr)
    if found:
        print(f"error: {len(found)} read(s) of saved data one bad entry can lose; "
              "see Scripts/check-persisted-reads.py", file=sys.stderr)
        return 65
    return 0


if __name__ == "__main__":
    sys.exit(main())
