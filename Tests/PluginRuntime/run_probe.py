#!/usr/bin/env python3
"""只运行本次项目内已签名的离屏测试子进程，并限制其运行时间。"""
import subprocess
import sys

if len(sys.argv) != 2:
    raise SystemExit("须指定本次项目内已签名的页脚探针")
try:
    result = subprocess.run([sys.argv[1]], timeout=45, check=False)
except subprocess.TimeoutExpired:
    raise SystemExit("页脚探针超过45秒，已终止本次测试子进程；不代表回归通过")
raise SystemExit(result.returncode)
