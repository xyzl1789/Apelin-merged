#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 doimty
"""radare2 backend for REA, speaking the ida-pro-mcp 2.x "database supervisor"
(headless, protocol "modern") MCP tool profile that REA's IDA provider adapts.

REA (rea-agents) already knows how to drive that profile: it copies the target
into a private workspace, calls ``idb_open`` and then the read-only analysis
tools below.  This server answers those tools with radare2 instead of IDA, so
REA's engine-backed tools (function inventory, assembly, pseudocode, callees,
xrefs, strings, containing-function lookup, function dossiers) work on hosts
without Ghidra/Hopper/IDA/JVM, such as Minis' ish-arm64 Alpine.

Transport: MCP over stdio, newline-delimited JSON-RPC 2.0. Pure stdlib; radare2
is driven through ``r2 -q0`` pipes (the same protocol r2pipe uses).

Environment:
  R2IDA_R2          radare2 executable (default: /opt/radare2/bin/radare2, else radare2 / r2 on PATH)
  R2IDA_ANALYSIS    analysis command run after open (default: "aaa" for files
                    up to R2IDA_AAA_MAX_BYTES, otherwise "aa;aac")
  R2IDA_AAA_MAX_BYTES  size threshold for the default (default 4194304)
  R2IDA_DECOMPILER  decompiler command: pdc (default), pdg (r2ghidra), pdd (r2dec).
                    When pdg/pdgo fails (Ghidra error, no output, radare2 crash),
                    the function is decompiled again with pdc and the result says so.
  R2IDA_MAX_SESSIONS   concurrently open databases (default 2)
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import traceback

SERVER_NAME = "rea-ish-r2"
SERVER_VERSION = "1.0.0"

TOOLS = [
    "idb_open", "idb_list", "idb_close", "server_health",
    "list_funcs", "lookup_funcs", "find_regex", "decompile", "disasm",
    "callees", "xrefs_to", "callgraph", "survey_binary", "string_at",
]

TOOL_DESCRIPTIONS = {
    "idb_open": "Open a binary in a private radare2 worker and run analysis.",
    "idb_list": "List open radare2 workers.",
    "idb_close": "Close a radare2 worker.",
    "server_health": "Report worker identity and analysis readiness.",
    "list_funcs": "Page through analysed functions.",
    "lookup_funcs": "Resolve function names or addresses (containing function).",
    "find_regex": "Search strings found by radare2 (izj) with a regular expression.",
    "decompile": "Pseudocode of a function (Ghidra decompiler via r2ghidra pdg when installed, else radare2 pdc).",
    "disasm": "Disassembly of a function.",
    "callees": "Direct call targets of functions.",
    "xrefs_to": "Cross references to addresses.",
    "callgraph": "Depth-0 call graph of a root function.",
    "survey_binary": "Mapped sections of the binary.",
    "string_at": "String at an address.",
}


def hx(value: int) -> str:
    return "0x%x" % int(value)


def parse_addr(text) -> int | None:
    if isinstance(text, int):
        return text
    if not isinstance(text, str):
        return None
    t = text.strip()
    try:
        if re.fullmatch(r"0[xX][0-9a-fA-F]+", t):
            return int(t, 16)
        if re.fullmatch(r"[0-9]+", t):
            return int(t, 10)
    except ValueError:
        return None
    return None


def find_r2() -> str:
    explicit = os.environ.get("R2IDA_R2")
    if explicit:
        return explicit
    # rea-ish's radare2 6.x build (install.sh); Alpine 3.21's own is 5.9.8
    bundled = "/opt/radare2/bin/radare2"
    if os.access(bundled, os.X_OK):
        return bundled
    for name in ("radare2", "r2"):
        found = shutil.which(name)
        if found:
            return found
    raise RuntimeError("radare2 was not found (/opt/radare2 or PATH); run rea-ish's install.sh")


class R2:
    """Minimal r2pipe: ``r2 -q0`` writes a NUL after every command's output."""

    def __init__(self, path: str):
        self.proc = subprocess.Popen(
            [find_r2(), "-q0", "-2", "-e", "scr.color=0", "-e", "scr.interactive=false",
             "-e", "bin.relocs.apply=true", "-e", "scr.utf8=false", path],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        )
        self.lock = threading.Lock()
        self._read_until_nul()  # banner / load

    def _read_until_nul(self) -> str:
        out = bytearray()
        stdout = self.proc.stdout
        while True:
            chunk = stdout.read1(65536) if hasattr(stdout, "read1") else stdout.read(1)
            if not chunk:
                raise RuntimeError("radare2 exited unexpectedly")
            idx = chunk.find(b"\x00")
            if idx >= 0:
                out += chunk[:idx]
                # r2 emits exactly one NUL per command; anything after is not expected
                break
            out += chunk
        return out.decode("utf-8", "replace")

    def cmd(self, command: str) -> str:
        with self.lock:
            self.proc.stdin.write((command.replace("\n", ";") + "\n").encode())
            self.proc.stdin.flush()
            return self._read_until_nul()

    def cmdj(self, command: str):
        text = self.cmd(command).strip()
        if not text:
            return None
        try:
            return json.loads(text)
        except json.JSONDecodeError:
            # some commands print warnings before the JSON
            start = min([i for i in (text.find("["), text.find("{")) if i >= 0], default=-1)
            if start < 0:
                return None
            return json.loads(text[start:])

    def close(self):
        try:
            self.proc.stdin.write(b"q!!\n")
            self.proc.stdin.flush()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=5)
        except Exception:
            self.proc.kill()


def pdg_ok(text: str) -> bool:
    """r2ghidra printed real pseudocode (not an error / usage / nothing)."""
    if not text.strip() or "Ghidra Decompiler Error" in text:
        return False
    return "{" in text and "}" in text


def fn_addr(entry) -> int:
    for key in ("addr", "offset"):
        if key in entry:
            return int(entry[key])
    raise KeyError("function address")


class Database:
    def __init__(self, session_id: str, input_path: str):
        self.session_id = session_id
        self.input_path = input_path
        with open(input_path, "rb") as fh:
            self.sha256 = hashlib.sha256(fh.read()).hexdigest()
        self.r2 = R2(input_path)
        size = os.path.getsize(input_path)
        default = "aaa" if size <= int(os.environ.get("R2IDA_AAA_MAX_BYTES", "4194304")) else "aa;aac"
        self.r2.cmd(os.environ.get("R2IDA_ANALYSIS", default))
        self.ready = True
        info = self.r2.cmdj("ij") or {}
        binfo = info.get("bin", {}) if isinstance(info, dict) else {}
        self.imagebase = int(binfo.get("baddr", 0) or 0)
        self.arch = binfo.get("arch")
        self._funcs = None
        self._strings = None
        self._asm = {}

    # ---- inventories -------------------------------------------------
    def funcs(self):
        if self._funcs is None:
            rows = self.r2.cmdj("aflj") or []
            funcs = []
            for row in rows:
                try:
                    funcs.append({"addr": fn_addr(row), "name": row.get("name") or hx(fn_addr(row)),
                                  "size": int(row.get("size") or row.get("realsz") or 0)})
                except (KeyError, TypeError, ValueError):
                    continue
            funcs.sort(key=lambda f: f["addr"])
            self._funcs = funcs
            self._by_addr = {f["addr"]: f for f in funcs}
            self._by_name = {}
            for f in funcs:
                self._by_name.setdefault(f["name"], f)
        return self._funcs

    def strings(self):
        if self._strings is None:
            rows = self.r2.cmdj("izj") or []
            out = []
            for row in rows:
                try:
                    out.append({"addr": int(row["vaddr"]), "string": str(row.get("string", ""))})
                except (KeyError, TypeError, ValueError):
                    continue
            self._strings = out
        return self._strings

    def containing(self, address: int):
        self.funcs()
        if address in self._by_addr:
            return self._by_addr[address]
        info = self.r2.cmdj("afij @ %d" % address)
        if isinstance(info, list) and info:
            try:
                start = fn_addr(info[0])
            except KeyError:
                return None
            f = self._by_addr.get(start)
            if f is None:
                f = {"addr": start, "name": info[0].get("name") or hx(start), "size": int(info[0].get("size") or 0)}
            return f
        return None

    def lookup(self, query: str):
        self.funcs()
        addr = parse_addr(query)
        if addr is not None:
            f = self.containing(addr)
            if f is None:
                in_segment = any(s["start"] <= addr < s["end"] for s in self.segments())
                return None, ("Not a function" if in_segment else "Not found")
            return f, None
        for candidate in (query, "sym." + query, "sym.imp." + query, "dbg." + query, "fcn." + query):
            f = self._by_name.get(candidate)
            if f is not None:
                return f, None
        # flag lookup (e.g. a symbol alias of a function entry)
        value = self.r2.cmd("?vi %s" % query.replace(";", "")).strip()
        if value.isdigit() and int(value) != 0:
            f = self._by_addr.get(int(value))
            if f is not None:
                return f, None
        return None, "Not found"

    def segments(self):
        rows = self.r2.cmdj("iSSj") or []
        if not [r for r in rows if isinstance(r, dict) and int(r.get("vsize", 0) or 0) > 0]:
            rows = self.r2.cmdj("iSj") or []
        segs = []
        for row in rows:
            if not isinstance(row, dict):
                continue
            try:
                start = int(row.get("vaddr", 0))
                size = int(row.get("vsize", 0) or 0)
            except (TypeError, ValueError):
                continue
            if size <= 0:
                continue
            segs.append({"name": row.get("name", ""), "start": start, "end": start + size,
                         "size": size, "perm": row.get("perm", "")})
        segs.sort(key=lambda s: (s["start"], s["end"]))
        return segs

    def assembly(self, f):
        key = f["addr"]
        if key not in self._asm:
            data = self.r2.cmdj("pdfj @ %d" % key) or {}
            lines = []
            for op in data.get("ops", []) if isinstance(data, dict) else []:
                try:
                    a = int(op.get("addr", op.get("offset")))
                except (TypeError, ValueError):
                    continue
                text = op.get("disasm") or op.get("opcode") or "invalid"
                lines.append({"addr": hx(a), "instruction": text})
            self._asm[key] = lines
        return self._asm[key]

    def call_targets(self, f):
        refs = self.r2.cmdj("axffj @ %d" % f["addr"]) or []
        targets = []
        seen = set()
        for ref in refs:
            if not isinstance(ref, dict) or ref.get("type") != "CALL":
                continue
            try:
                to = int(ref["ref"])
            except (KeyError, TypeError, ValueError):
                continue
            if to in seen:
                continue
            seen.add(to)
            targets.append(to)
        return targets


class Server:
    def __init__(self):
        self.dbs: dict[str, Database] = {}
        self.max_sessions = int(os.environ.get("R2IDA_MAX_SESSIONS", "2"))

    def db(self, args) -> Database:
        name = args.get("database")
        if name is None and len(self.dbs) == 1:
            return next(iter(self.dbs.values()))
        if name not in self.dbs:
            raise ToolError("Session not found: %s" % name)
        return self.dbs[name]

    # ---- lifecycle ---------------------------------------------------
    def t_idb_open(self, args):
        path = args.get("input_path")
        if not path or not os.path.isfile(path):
            return {"error": "Input not found: %s" % path}
        sid = args.get("preferred_session_id") or ("r2-%d" % (len(self.dbs) + 1))
        if sid in self.dbs:
            return {"error": "Session already exists: %s" % sid}
        if len(self.dbs) >= self.max_sessions:
            return {"error": "Too many open radare2 workers (R2IDA_MAX_SESSIONS=%d)" % self.max_sessions}
        try:
            self.dbs[sid] = Database(sid, path)
        except Exception as exc:  # noqa: BLE001
            return {"error": "radare2 failed to open %s: %s" % (path, exc)}
        return {"success": True, "session": {"session_id": sid, "input_path": path,
                                             "backend": "radare2"}}

    def t_idb_list(self, args):
        return {"sessions": [{"session_id": d.session_id, "input_path": d.input_path, "owned": True,
                              "backend": "worker", "is_active": True, "engine": "radare2"}
                             for d in self.dbs.values()]}

    def t_idb_close(self, args):
        sid = args.get("database")
        d = self.dbs.pop(sid, None)
        if d is None:
            return {"error": "Session not found: %s" % sid}
        d.r2.close()
        return {"success": True, "session_id": sid, "saved": False, "owned": True, "backend": "worker"}

    def t_server_health(self, args):
        d = self.db(args)
        return {"status": "ok", "input_path": d.input_path, "input_sha256": d.sha256, "idb_path": None,
                "imagebase": hx(d.imagebase), "auto_analysis_ready": bool(d.ready),
                "module": os.path.basename(d.input_path), "engine": "radare2",
                "engine_version": R2_VERSION}

    # ---- analysis ----------------------------------------------------
    def t_list_funcs(self, args):
        d = self.db(args)
        queries = args.get("queries") or {}
        if isinstance(queries, list):
            queries = queries[0] if queries else {}
        offset = int(queries.get("offset", 0) or 0)
        count = int(queries.get("count", 100) or 100)
        flt = queries.get("filter")
        funcs = d.funcs()
        if flt:
            rx = re.compile(flt)
            funcs = [f for f in funcs if rx.search(f["name"])]
        page = funcs[offset:offset + count]
        nxt = offset + count if offset + count < len(funcs) else None
        return [{"data": [{"addr": hx(f["addr"]), "name": f["name"], "size": hx(f["size"])} for f in page],
                 "next_offset": nxt}]

    def t_lookup_funcs(self, args):
        d = self.db(args)
        queries = args.get("queries") or []
        if isinstance(queries, str):
            queries = [queries]
        rows = []
        for q in queries:
            f, error = d.lookup(str(q))
            rows.append({"query": q, "fn": None if f is None else {"addr": hx(f["addr"]), "name": f["name"],
                                                                     "size": hx(f["size"])},
                         "error": error})
        return rows

    def t_find_regex(self, args):
        d = self.db(args)
        pattern = args.get("pattern") or ".*"
        offset = int(args.get("offset", 0) or 0)
        limit = int(args.get("limit", 100) or 100)
        try:
            rx = re.compile(pattern)
        except re.error as exc:
            return {"matches": [], "cursor": {"done": True}, "error": "invalid regex: %s" % exc}
        hits = [s for s in d.strings() if rx.search(s["string"])]
        page = hits[offset:offset + limit]
        cursor = {"next": offset + limit} if offset + limit < len(hits) else {"done": True}
        return {"matches": [{"addr": hx(s["addr"]), "string": s["string"]} for s in page], "cursor": cursor}

    def t_string_at(self, args):
        d = self.db(args)
        addr = parse_addr(args.get("addr"))
        hits = [s for s in d.strings() if s["addr"] == addr]
        return {"matches": [{"addr": hx(s["addr"]), "string": s["string"]} for s in hits], "cursor": {"done": True}}

    def _fn_for(self, d, addr_text):
        addr = parse_addr(addr_text)
        if addr is None:
            f, _ = d.lookup(str(addr_text))
        else:
            f = d.containing(addr)
        return f

    def t_disasm(self, args):
        d = self.db(args)
        f = self._fn_for(d, args.get("addr"))
        if f is None:
            return {"asm": None, "error": "Not a function", "cursor": {"done": True}}
        lines = d.assembly(f)
        offset = int(args.get("offset", 0) or 0)
        count = int(args.get("max_instructions", 100) or 100)
        page = lines[offset:offset + count]
        cursor = {"next": offset + count} if offset + count < len(lines) else {"done": True}
        return {"asm": {"name": f["name"], "start_ea": hx(f["addr"]), "lines": page}, "cursor": cursor}

    def t_decompile(self, args):
        d = self.db(args)
        f = self._fn_for(d, args.get("addr"))
        if f is None:
            return {"code": None, "error": "Not a function", "cursor": {"done": True}}
        cmd = os.environ.get("R2IDA_DECOMPILER", "pdc")
        if cmd not in ("pdc", "pdg", "pdd", "pdda", "pdgo"):
            cmd = "pdc"
        note = None
        if cmd.startswith("pdg") and getattr(d, "pdg_broken", False):
            note = "r2ghidra crashed radare2 earlier in this session"
            cmd = "pdc"
        try:
            text = d.r2.cmd("%s @ %d" % (cmd, f["addr"])).rstrip("\n")
        except RuntimeError:
            if not cmd.startswith("pdg"):
                raise
            # r2ghidra took radare2 down: reopen the database, stay on pdc
            d = self._reopen(d)
            d.pdg_broken = True
            note = "r2ghidra crashed radare2 (database reopened)"
            cmd, text = "pdc", ""
        if cmd.startswith("pdg") and not pdg_ok(text):
            first = next((ln.strip() for ln in text.split("\n") if ln.strip()), "")
            note = "r2ghidra %s failed%s" % (cmd, (": " + first[:200]) if first else " (no output)")
            cmd, text = "pdc", ""
        if note is not None:
            text = d.r2.cmd("pdc @ %d" % f["addr"]).rstrip("\n")
            if text.strip():
                text = "/* %s; radare2 pdc output follows */\n%s" % (note.replace("*/", "* /"), text)
        if not text.strip():
            return {"code": None, "error": "radare2 %s produced no output" % cmd, "cursor": {"done": True}}
        all_lines = text.split("\n")
        offset = int(args.get("offset", 0) or 0)
        count = int(args.get("max_lines", 100) or 100)
        page = all_lines[offset:offset + count]
        cursor = {"next": offset + count} if offset + count < len(all_lines) else {"done": True}
        out = {"code": "\n".join(page), "cursor": cursor, "line_count": len(page),
               "total_lines": len(all_lines), "decompiler": cmd}
        if note is not None:
            out["fallback_reason"] = note
        return out

    def _reopen(self, d):
        try:
            d.r2.close()
        except Exception:  # noqa: BLE001
            pass
        nd = Database(d.session_id, d.input_path)
        self.dbs[d.session_id] = nd
        return nd

    def t_xrefs_to(self, args):
        d = self.db(args)
        addrs = args.get("addrs") or []
        if isinstance(addrs, str):
            addrs = [addrs]
        limit = int(args.get("limit", 1000) or 1000)
        out = []
        for a in addrs:
            addr = parse_addr(a)
            if addr is None:
                f, _ = d.lookup(str(a))
                addr = None if f is None else f["addr"]
            if addr is None:
                out.append({"xrefs": None, "error": "Not found"})
                continue
            rows = d.r2.cmdj("axtj @ %d" % addr) or []
            xrefs = []
            for r in rows:
                try:
                    src = int(r["from"])
                except (KeyError, TypeError, ValueError):
                    continue
                kind = "code" if r.get("type") in ("CALL", "CODE", "JUMP") else "data"
                fn = None
                if r.get("fcn_addr") is not None:
                    owner = d.containing(int(r["fcn_addr"]))
                    if owner is not None:
                        fn = {"addr": hx(owner["addr"]), "name": owner["name"]}
                xrefs.append({"addr": hx(src), "type": kind, "fn": fn})
            more = len(xrefs) > limit
            out.append({"xrefs": xrefs[:limit], "more": more})
        return out

    def _callees(self, d, f):
        result = []
        for to in d.call_targets(f):
            target = d.containing(to)
            if target is not None and target["addr"] == to:
                ext = target["name"].startswith(("sym.imp.", "imp.", "reloc."))
                result.append({"addr": hx(to), "name": target["name"],
                               "type": "external" if ext else "internal"})
            else:
                name = d.r2.cmd("fd %d" % to).strip() or hx(to)
                result.append({"addr": hx(to), "name": name, "type": "external"})
        return result

    def t_callees(self, args):
        d = self.db(args)
        addrs = args.get("addrs") or []
        if isinstance(addrs, str):
            addrs = [addrs]
        limit = int(args.get("limit", 500) or 500)
        out = []
        for a in addrs:
            f = self._fn_for(d, a)
            if f is None:
                out.append({"callees": None, "error": "Not a function"})
                continue
            rows = self._callees(d, f)
            out.append({"callees": rows[:limit], "more": len(rows) > limit})
        return out

    def t_callgraph(self, args):
        d = self.db(args)
        roots = args.get("roots") or []
        if isinstance(roots, str):
            roots = [roots]
        cap = 100000
        out = []
        for root in roots:
            f = self._fn_for(d, root)
            if f is None:
                out.append({"root": str(root), "error": "Not a function", "nodes": [], "edges": []})
                continue
            nodes = [{"addr": hx(f["addr"]), "name": f["name"]}]
            edges = []
            for to in d.call_targets(f):
                target = d.containing(to)
                if target is None or target["addr"] != to:
                    continue
                nodes.append({"addr": hx(to), "name": target["name"]})
                edges.append({"from": hx(f["addr"]), "to": hx(to), "type": "call"})
            out.append({"root": hx(f["addr"]), "nodes": nodes, "edges": edges, "truncated": False,
                        "limit_reason": None, "max_edges_per_func": cap, "per_func_capped": False})
        return out

    def t_survey_binary(self, args):
        d = self.db(args)
        segs = d.segments()
        return {"statistics": {"total_segments": len(segs)},
                "segments": [{"name": s["name"], "start": hx(s["start"]), "end": hx(s["end"]),
                              "size": hx(s["size"]), "perm": s["perm"]} for s in segs]}


class ToolError(Exception):
    pass


def r2_version() -> str:
    try:
        out = subprocess.run([find_r2(), "-v"], capture_output=True, text=True, timeout=30).stdout
        return out.splitlines()[0].strip() if out else "unknown"
    except Exception:  # noqa: BLE001
        return "unavailable"


R2_VERSION = "unknown"


def main():
    global R2_VERSION
    if len(sys.argv) > 1 and sys.argv[1] in ("--version", "-v"):
        print("%s %s (%s)" % (SERVER_NAME, SERVER_VERSION, r2_version()))
        return 0
    R2_VERSION = r2_version()
    server = Server()
    out = sys.stdout

    def send(msg):
        out.write(json.dumps(msg, ensure_ascii=False, separators=(",", ":")) + "\n")
        out.flush()

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            send({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "parse error"}})
            continue
        method = msg.get("method")
        mid = msg.get("id")
        if mid is None:
            continue  # notification
        try:
            if method == "initialize":
                params = msg.get("params") or {}
                result = {"protocolVersion": params.get("protocolVersion", "2025-06-18"),
                          "capabilities": {"tools": {"listChanged": False}},
                          "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION},
                          "instructions": "radare2 backend (%s) for REA's IDA headless profile" % R2_VERSION}
            elif method == "ping":
                result = {}
            elif method == "tools/list":
                result = {"tools": [{"name": n, "description": TOOL_DESCRIPTIONS[n],
                                     "inputSchema": {"type": "object", "additionalProperties": True}}
                                    for n in TOOLS]}
            elif method == "resources/list":
                result = {"resources": []}
            elif method == "prompts/list":
                result = {"prompts": []}
            elif method == "tools/call":
                params = msg.get("params") or {}
                name = params.get("name")
                args = params.get("arguments") or {}
                handler = getattr(server, "t_" + str(name), None)
                if name not in TOOLS or handler is None:
                    result = {"content": [{"type": "text", "text": "unknown tool %s" % name}], "isError": True}
                else:
                    try:
                        value = handler(args)
                        result = {"content": [{"type": "text", "text": json.dumps(value, ensure_ascii=False)}]}
                    except ToolError as exc:
                        result = {"content": [{"type": "text", "text": json.dumps({"error": str(exc)})}]}
                    except Exception as exc:  # noqa: BLE001
                        traceback.print_exc(file=sys.stderr)
                        result = {"content": [{"type": "text", "text": "%s: %s" % (type(exc).__name__, exc)}],
                                  "isError": True}
            else:
                send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "method not found"}})
                continue
            send({"jsonrpc": "2.0", "id": mid, "result": result})
        except Exception as exc:  # noqa: BLE001
            send({"jsonrpc": "2.0", "id": mid, "error": {"code": -32603, "message": str(exc)}})
    for d in list(server.dbs.values()):
        d.r2.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
