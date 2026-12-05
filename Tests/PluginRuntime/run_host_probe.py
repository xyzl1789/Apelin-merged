#!/usr/bin/env python3
"""仅启动本次项目内签名夹具；宿主子进程也有生产四秒墙钟监督。"""
import subprocess
import sys

if len(sys.argv) != 3:
    raise SystemExit("须指定探针和项目内合成根")
try:
    result = subprocess.run(sys.argv[1:], timeout=45, check=False)
except subprocess.TimeoutExpired:
    raise SystemExit("宿主探针超过 45 秒，已终止本次探针；不得认定资源监督通过")
raise SystemExit(result.returncode)
