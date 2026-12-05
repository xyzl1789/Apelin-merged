#!/usr/bin/env python3
"""只启动一次项目内已签名存储探针，访问它本次专属的临时夹具目录。"""
import subprocess
import sys

if len(sys.argv) != 3:
    raise SystemExit("须指定签名探针及本次临时夹具根")
try:
    result = subprocess.run(sys.argv[1:], timeout=45, check=False)
except subprocess.TimeoutExpired:
    raise SystemExit("存储探针超过 45 秒，已终止本次测试子进程，不能认定验收通过")
raise SystemExit(result.returncode)
