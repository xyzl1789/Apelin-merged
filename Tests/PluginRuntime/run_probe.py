#!/usr/bin/env python3
"""仅监管本次启动的测试子进程；CPU 预算失效时也不让测试无限挂起。"""
import subprocess
import sys

if len(sys.argv) not in (2, 3) or (len(sys.argv) == 3 and sys.argv[2] != "--missing-budget"):
    raise SystemExit("须指定本次项目内签名探针，可选 --missing-budget")
try:
    result = subprocess.run(sys.argv[1:], timeout=45, check=False)
except subprocess.TimeoutExpired:
    raise SystemExit("JS 探针超过 45 秒，已终止本次测试子进程；不得认定预算验收通过")
raise SystemExit(result.returncode)
