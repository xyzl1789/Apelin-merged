#!/usr/bin/env python3
"""只启动项目本次签名的工程解析探针，读取本仓库工程文件。"""
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
if len(sys.argv) != 3:
    raise SystemExit("须指定本次工程解析探针及工程文件")
program = Path(sys.argv[1]).resolve(strict=True)
project = Path(sys.argv[2]).resolve(strict=True)
if ROOT / ".build" not in program.parents or program.name != "plugin-project-probe":
    raise SystemExit("仅允许本仓库临时目录的工程解析探针")
if project != ROOT / "Apelin.xcodeproj/project.pbxproj":
    raise SystemExit("工程解析仅接收本仓库的实际工程")
try:
    result = subprocess.run(sys.argv[1:], timeout=45, check=False)
except subprocess.TimeoutExpired:
    raise SystemExit("工程解析超过45秒，已终止本次测试子进程")
raise SystemExit(result.returncode)
