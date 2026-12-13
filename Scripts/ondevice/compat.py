# 移植自 Luros e62b0ca0fa0f0218a76eb42eef7b42d19dfba958 的 Scripts/ondevice/compat.py
"""只在输出目录内适配 Swift 5.10 的语法。"""
from __future__ import annotations

import hashlib
import re
from pathlib import Path


def _scan_string_or_comment(text: str, i: int) -> int | None:
    """If text[i:] starts a Swift comment or string literal, return its end index."""
    n = len(text)
    c = text[i]
    # Line comment
    if c == "/" and i + 1 < n and text[i + 1] == "/":
        j = text.find("\n", i + 2)
        return n if j < 0 else j
    # Nested block comment /* ... */
    if c == "/" and i + 1 < n and text[i + 1] == "*":
        depth = 1
        j = i + 2
        while j + 1 < n and depth > 0:
            if text[j] == "/" and text[j + 1] == "*":
                depth += 1
                j += 2
            elif text[j] == "*" and text[j + 1] == "/":
                depth -= 1
                j += 2
            else:
                j += 1
        return j if depth == 0 else n
    # Raw string #"..."# or #"""..."""#
    if c == "#":
        m = re.match(r'#+"', text[i:])
        if m:
            hashes = m.group(0).count("#")
            is_multi = text[i + hashes : i + hashes + 3] == '"""'
            if is_multi:
                close = '"""' + "#" * hashes
                j = text.find(close, i + hashes + 3)
            else:
                close = '"' + "#" * hashes
                j = text.find(close, i + hashes + 1)
            return n if j < 0 else j + len(close)
    # Multi-line string """..."""
    if c == '"' and text[i : i + 3] == '"""':
        j = i + 3
        while j < n:
            if text[j] == "\\":
                j += 2
                continue
            if text[j : j + 3] == '"""':
                return j + 3
            j += 1
        return n
    # Single-line string "..." (handling \(...) interpolation)
    if c == '"':
        j = i + 1
        depth = 0
        while j < n:
            ch = text[j]
            if ch == "\\":
                if j + 1 < n and text[j + 1] == "(":
                    depth += 1
                    j += 2
                    continue
                j += 2
                continue
            if depth > 0:
                if ch == "(":
                    depth += 1
                elif ch == ")":
                    depth -= 1
                j += 1
                continue
            if ch == '"':
                return j + 1
            if ch == "\n":
                return j
            j += 1
        return n
    return None


def remove_trailing_commas(text: str) -> str:
    """Drop SE-0439 trailing commas directly before `)` (Swift 6.1 -> 5.10)."""
    out: list[str] = []
    i = 0
    n = len(text)
    stack: list[str] = []
    while i < n:
        end = _scan_string_or_comment(text, i)
        if end is not None:
            out.append(text[i:end])
            i = end
            continue
        c = text[i]
        if c in "([{":
            stack.append(c)
            out.append(c)
            i += 1
            continue
        if c in ")]}":
            if stack:
                stack.pop()
            out.append(c)
            i += 1
            continue
        if c == "," and stack and stack[-1] == "(":
            j = i + 1
            while j < n:
                if text[j] in " \t\r\n":
                    j += 1
                    continue
                ce = _scan_string_or_comment(text, j)
                if ce is not None and text[j] == "/":
                    j = ce
                    continue
                break
            if j < n and text[j] == ")":
                i += 1
                continue
        out.append(c)
        i += 1
    return "".join(out)


# Safe Swift 6 -> 5.10 syntax normalizations applied only outside strings/comments
_TYPED_THROWS_RE = re.compile(r"\bthrows\s*\(\s*[A-Za-z0-9_.\s<>]+\s*\)")
_SENDING_PARAM_RE = re.compile(r"(?<=[:(,>])\s*\bsending\s+(?=[A-Za-z_@(\[])")
_NONISOLATED_UNSAFE_RE = re.compile(r"\bnonisolated\s*\(\s*unsafe\s*\)\s*")
_SENDABLE_METATYPE_RE = re.compile(r"\bSendableMetatype\b")
_COMPACTMAP_SELF_RE = re.compile(r"\.compactMap\(\s*\\\.self\s*\)")
_FLATMAP_SELF_RE = re.compile(r"\.flatMap\(\s*\\\.self\s*\)")
_FILTER_SELF_RE = re.compile(r"\.filter\(\s*\\\.self\s*\)")
_ALLSATISFY_SELF_RE = re.compile(r"\.allSatisfy\(\s*\\\.self\s*\)")
_ACCESS_LEVEL_IMPORT_RE = re.compile(r"(?m)^([ \t]*)(?:public|package|internal|fileprivate|private)\s+(?=(?:@preconcurrency\s+)?import\b)")
_WEAK_SELF_TASK_RE = re.compile(r"\bTask\s*\{\s*await\s+self\?\.")


def _rewrite_code_chunk(chunk: str) -> str:
    chunk = _TYPED_THROWS_RE.sub("throws", chunk)
    chunk = _SENDING_PARAM_RE.sub(" ", chunk)
    chunk = _SENDABLE_METATYPE_RE.sub("Sendable", chunk)
    chunk = _COMPACTMAP_SELF_RE.sub(".compactMap { $0 }", chunk)
    chunk = _FLATMAP_SELF_RE.sub(".flatMap { $0 }", chunk)
    chunk = _FILTER_SELF_RE.sub(".filter { $0 }", chunk)
    chunk = _ALLSATISFY_SELF_RE.sub(".allSatisfy { $0 }", chunk)
    chunk = _ACCESS_LEVEL_IMPORT_RE.sub(r"\1", chunk)
    chunk = _WEAK_SELF_TASK_RE.sub("Task { [weak self] in await self?.", chunk)
    # Strip `@preconcurrency` before protocol conformances (not before import/func/var/class/struct/protocol/actor)
    if "@preconcurrency" in chunk:
        chunk = re.sub(
            r"([:,]\s*)@preconcurrency\s+([A-Z][A-Za-z0-9_.]*)",
            r"\1\2",
            chunk,
        )
    return chunk


def apply_swift510_compat(text: str) -> str:
    """Apply token-aware Swift 6 -> 5.10 syntax rewrites without touching strings or comments."""
    text = remove_trailing_commas(text)
    out: list[str] = []
    i = 0
    n = len(text)
    code_start = 0
    while i < n:
        end = _scan_string_or_comment(text, i)
        if end is not None:
            if i > code_start:
                out.append(_rewrite_code_chunk(text[code_start:i]))
            out.append(text[i:end])
            i = end
            code_start = i
            continue
        i += 1
    if code_start < n:
        out.append(_rewrite_code_chunk(text[code_start:n]))
    return "".join(out)


# --- Clean Dev-Flavor Source Overlay (only applied when flavor == "dev") -----

_FILE_COMPAT_PATCHES: dict[str, list[tuple[str, str]]] = {
    "Apelind/Session/WorkerSupervisor.swift": [
        (
            "Task { await self?.forget(worker) }",
            "Task { [weak self] in await self?.forget(worker) }",
        ),
    ],
    "Vendor/packages/kwwk/Sources/KWWKAI/OpenAI/OpenAIResponsesProvider.swift": [
        (
            "let driveTask = Task {\n                try await self.drive(\n                    events: parseSSE(bytes: stream),",
            "let driveStream = stream\n            let driveTask = Task {\n                try await self.drive(\n                    events: parseSSE(bytes: driveStream),",
        ),
    ],
    "Vendor/packages/kwwk/Sources/KWWKAgent/Subagents/SubagentTool.swift": [
        (
            "split(whereSeparator: \\Character.isWhitespace)",
            "split(whereSeparator: { $0.isWhitespace })",
        ),
    ],
    "Packages/ApelinAgent/Sources/ApelinAgent/Session/AgentSession.swift": [
        (
            "runTask = Task { [weak self] in\n                    do {\n                        try await publication.value",
            "runTask = Task { [weak self, images] in\n                    do {\n                        try await publication.value",
        ),
        (
            "Task { [runner, configuration] in\n            _ = await runner.pluginClient.runHook(",
            "Task { [runner, configuration, reason] in\n            _ = await runner.pluginClient.runHook(",
        ),
    ],
    "Vendor/packages/litext/Sources/Litext/TextLabelView/TextLabelView.swift": [
        (
            "if let activeHighlightRegion,\n               let highlightLayer = activeHighlightRegion.associatedObject as? CALayer\n            {\n                highlightLayer.removeFromSuperlayer()\n            }",
            "if let activeHighlightRegion {\n                MainActor.assumeIsolated {\n                    (activeHighlightRegion.associatedObject as? CALayer)?.removeFromSuperlayer()\n                }\n            }",
        ),
    ],
    "Vendor/packages/markdownview/Sources/MarkdownView/MarkdownTheme/MarkdownTheme.swift": [
        (
            "@MainActor static var `default`: MarkdownTheme = .init()",
            "static var `default`: MarkdownTheme = .init()",
        ),
    ],
    "Vendor/packages/scrubberkit/Sources/ScrubberKit/Supplements/URLsReranker.swift": [
        (
            "snippets.compactMap(\\.url)",
            "snippets.compactMap { $0.url }",
        ),
    ],
    "Apelin/Interface/Chats/ChatController.swift": [
        (
            "let list = messageList.frame",
            "let list: CGRect = messageList.frame",
        ),
    ],
    "Apelin/Interface/Root/SidebarSessionsController.swift": [
        (
            "delete(id, from: .sidebarRow, presenter: self)",
            "self.delete(id, from: .sidebarRow, presenter: self)",
        ),
    ],
    "Apelin/Interface/Plugins/PluginWebPanelController.swift": [
        (
            "private static func escapeForInlineJS(_ json: String) -> String",
            "private nonisolated static func escapeForInlineJS(_ json: String) -> String",
        ),
    ],
    "Apelin/Plugins/Runtime/PluginHostServer.swift": [
        (
            "var response = PluginRPCResponse(id: req.id, error: \"Internal error\")",
            "nonisolated(unsafe) var response = PluginRPCResponse(id: req.id, error: \"Internal error\")",
        ),
    ],
    "Apelin/Plugins/Runtime/PluginStore.swift": [
        (
            "expected \\(expected.prefix(12)), got \\(actual.prefix(12))",
            "expected \\(String(expected.prefix(12))), got \\(String(actual.prefix(12)))",
        ),
    ],
}


def stage_swift_file(src: Path, dst: Path, rel_from_root: str) -> str:
    """Stage one Swift file, writing only if changed; returns SHA-256 of staged content."""
    raw = src.read_text(encoding="utf-8")
    staged = apply_swift510_compat(raw)
    norm = rel_from_root.replace("\\", "/")
    for old, new in _FILE_COMPAT_PATCHES.get(norm, ()):
        staged = staged.replace(old, new)
    encoded = staged.encode("utf-8")
    digest = hashlib.sha256(encoded).hexdigest()
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.is_file():
        existing = dst.read_bytes()
        if existing == encoded:
            return digest
    dst.write_bytes(encoded)
    return digest
