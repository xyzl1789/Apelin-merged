#!/usr/bin/env python3
"""Fail when the app can exit without QuietExit, except child-role dispatch.

The app process exits through QuietExit.run. `main.swift` also dispatches
standalone child roles before UIApplicationMain; those processes must terminate
when their entry point returns, so only the three explicit child-role exits
are allowed there.

Usage: check-app-exits.py <repository-root>

Exit 0 when clean, 65 when an unapproved exit call is found, 64 on bad usage.
"""

import os
import re
import sys

EXIT_CALL = re.compile(r"\b_?exit\s*\(")
APP_MAIN = "Apelin/main.swift"
ALLOWED_CHILD_EXITS = frozenset(
    {
        "exit(PetHUDHost.run(interactive: interactive, instance: instance))",
        "exit(APPluginHostMain())",
        "exit(EX_USAGE)",
    }
)


def check_sources(sources):
    """Return `path:line` entries for calls outside the narrow allowlist."""
    problems = []
    for relative, text in sorted(sources.items()):
        relative = relative.replace("\\", "/")
        if relative.endswith("/QuietExit.swift") or relative == "QuietExit.swift":
            continue
        for number, line in enumerate(text.splitlines(), 1):
            if line.lstrip().startswith("//") or not EXIT_CALL.search(line):
                continue
            if relative == APP_MAIN and line.strip() in ALLOWED_CHILD_EXITS:
                continue
            problems.append(f"{relative}:{number}: {line.strip()}")
    return problems


def read_app_sources(root):
    sources = {}
    app_root = os.path.join(root, "Apelin")
    for folder, _, names in os.walk(app_root):
        for name in sorted(names):
            if name.endswith(".swift"):
                path = os.path.join(folder, name)
                relative = os.path.relpath(path, root).replace(os.sep, "/")
                with open(path, encoding="utf-8") as handle:
                    sources[relative] = handle.read()
    return sources


def main():
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 64
    problems = check_sources(read_app_sources(sys.argv[1]))
    if problems:
        print("error: the app exits through QuietExit.run only:", file=sys.stderr)
        print("\n".join(problems), file=sys.stderr)
        return 65
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
