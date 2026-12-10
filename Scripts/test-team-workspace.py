#!/usr/bin/env python3
"""Compile and run the real persistent team store on a prepared iOS device.

Requires SDKROOT, Swift and ldid. It installs nothing and uses project-local
fixtures. Full make check, host integration and UI verification remain required.
"""
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "build" / "team-workspace-checks"
OUT.mkdir(parents=True, exist_ok=True)
SDK = os.environ.get("SDKROOT")
if not SDK:
    sys.exit("SDKROOT is required on the device")

def run(args):
    subprocess.run(args, cwd=ROOT, check=True)

run([sys.executable, "Scripts/device/build.py", "--modules", "LurosProtocol"])
run(["swiftc", "-swift-version", "5", "-target", "arm64e-apple-ios16.0", "-sdk", SDK,
     "-I", "Builds/Device/modules", "-module-cache-path", "Builds/Device/module-cache",
     "-parse-as-library", "Lurosd/Session/Agent/AgentTeamStore.swift",
     "Tests/TeamCollaboration/TeamWorkspaceChecks.swift", "Builds/Device/objects/LurosCore.o",
     "Builds/Device/objects/LurosProtocol.o", "-o", "build/team-workspace-checks/check"])
run(["ldid", "-SExtensions/Development/com.xyzl.idetest.dev.cli/templates/c/Packaging/Tool.entitlements",
     "build/team-workspace-checks/check"])
run(["build/team-workspace-checks/check", "build/team-workspace-checks"])
run(["swiftc", "-swift-version", "5", "-target", "arm64e-apple-ios16.0", "-sdk", SDK,
     "-I", "Builds/Device/modules", "-module-cache-path", "Builds/Device/module-cache",
     "-parse-as-library", "Lurosd/Session/Agent/AgentTeamStore.swift", "Lurosd/Dispatch/AgentTeamHandler.swift",
     "Tests/TeamCollaboration/TeamHostChecks.swift", "Builds/Device/objects/LurosCore.o",
     "Builds/Device/objects/LurosProtocol.o", "-o", "build/team-workspace-checks/host-check"])
run(["ldid", "-SExtensions/Development/com.xyzl.idetest.dev.cli/templates/c/Packaging/Tool.entitlements",
     "build/team-workspace-checks/host-check"])
run(["build/team-workspace-checks/host-check", "build/team-workspace-checks"])
