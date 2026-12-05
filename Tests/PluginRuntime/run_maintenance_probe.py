#!/usr/bin/env python3
"""只运行项目内已签名的纯 Swift 维护模型回归，不读取插件或启动宿主。"""
import subprocess
import sys

if len(sys.argv) != 2:
    raise SystemExit("须指定已签名维护模型回归程序")
try:
    result = subprocess.run(sys.argv[1:], timeout=45, check=False)
except subprocess.TimeoutExpired:
    raise SystemExit("维护模型回归超过 45 秒，已终止本次测试，不能认定通过")
raise SystemExit(result.returncode)
