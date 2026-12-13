"""仅使用已准备的工具链与本地依赖，检查失败时不启动编译。"""
from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

from .compiler import BuildEngine, CompileError
from .env import BUILD_ROOT, ROOT, BuildEnv, _parse_xcconfig, ensure_sdk_overlay, logical_path
from .manifests import build_graph

PROJECT = ROOT / 'Apelin.xcodeproj'
LOCKFILE = PROJECT / 'project.xcworkspace/xcshareddata/swiftpm/Package.resolved'
PRODUCTS = ('Apelin', 'apelind', 'apelin-environment', 'apelin-build', 'apelin-agent',
            'apelin-diagnostics', 'apelin-log-reader')


def configuration():
    base = _parse_xcconfig(ROOT / 'Configuration/Base.xcconfig')
    version = _parse_xcconfig(ROOT / 'Configuration/Version.xcconfig')
    project = (PROJECT / 'project.pbxproj').read_text()
    if not re.search(r'PRODUCT_BUNDLE_IDENTIFIER\s*=\s*"?wiki\.qaq\.apelin"?;', project):
        raise ValueError('未找到主应用的安装标识')
    return version['MARKETING_VERSION'], version['CURRENT_PROJECT_VERSION'], base['IPHONEOS_DEPLOYMENT_TARGET']


def pins():
    entries = json.loads(LOCKFILE.read_text())['pins']
    return {item['identity']: item['state']['revision'] for item in entries}


def dependency_errors(graph, targets):
    seen, errors = set(), set()
    todo = list(targets)
    while todo:
        name = todo.pop()
        if name in seen:
            continue
        seen.add(name)
        if name == 'XPC':
            continue  # 编译时由 SDK 补充模块提供。
        if name in graph.targets:
            spec = graph.targets[name]
            if spec.kind == 'binary' and (not spec.xcframework_lib or not spec.xcframework_lib.is_file()):
                errors.add('缺少二进制依赖 ' + name)
            todo.extend(spec.deps)
        elif graph.products.get(name):
            # SwiftPM 的产品成员只能是目标，不能用另一个同名产品补齐。
            for member in graph.products[name]:
                if member in graph.targets:
                    todo.append(member)
                else:
                    errors.add('缺少依赖 ' + member)
        else:
            errors.add('缺少依赖 ' + name)
    return sorted(errors)


def tool_errors(env):
    errors = []
    sdk, tools = env.get('SDKROOT'), env.get('APELIN_TOOLCHAIN_BIN')
    if not sdk or not (Path(sdk) / 'SDKSettings.plist').is_file() and not (Path(sdk) / 'SDKSettings.json').is_file():
        errors.append('需要 SDKROOT 指向已准备的 iPhoneOS SDK')
    for name in ('swiftc', 'clang', 'ar'):
        if not tools or not os.access(Path(tools) / name, os.X_OK):
            errors.append(f'已准备的工具链缺少 {name}，请检查 APELIN_TOOLCHAIN_BIN')
    if not any('swiftc' in error for error in errors):
        result = subprocess.run([str(Path(tools) / 'swiftc'), '--version'], capture_output=True, text=True, timeout=15)
        version = re.search(r'Swift version (\d+)\.(\d+)', result.stdout + result.stderr)
        if result.returncode or not version or tuple(map(int, version.groups())) < (5, 10):
            errors.append('需要可在当前设备执行的 Swift 5.10 或更新工具链')
    return errors


def fingerprint(paths, settings):
    digest = hashlib.sha256(json.dumps(settings, sort_keys=True).encode())
    for path in sorted(set(paths)):
        digest.update(os.fsencode(os.path.relpath(path, ROOT)) + b'\0')
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def build_environment(args):
    sdk, tools = os.environ['SDKROOT'], os.environ['APELIN_TOOLCHAIN_BIN']
    version, number, deployment = configuration()
    bootstrap = 'roothide' if any(re.fullmatch(r'\.jbroot-[a-fA-F0-9]{16}', part) for part in ROOT.parts) else 'rootless'
    inputs = [PROJECT / 'project.pbxproj', LOCKFILE, *Path(__file__).parent.glob('*.py'),
              *(ROOT / 'Configuration').glob('*.xcconfig')]
    for directory in ('Apelin', 'Apelind', 'Shared', 'Packages', 'Workers', 'Vendor/packages'):
        for folder, dirs, files in os.walk(ROOT / directory):
            dirs[:] = [d for d in dirs if d not in ('.git', '.build', 'Tests')]
            inputs.extend(Path(folder) / f for f in files if f.endswith(('.h', '.hpp', '.modulemap')) or f == 'Package.swift')
    sdk_id = [(p.name, hashlib.sha256(p.read_bytes()).hexdigest())
              for p in sorted(Path(sdk).glob('SDKSettings.*')) if p.is_file()]
    tools_id = [(n, (Path(tools) / n).stat().st_mtime_ns, (Path(tools) / n).stat().st_size)
                for n in ('swiftc', 'clang', 'ar')]
    key = fingerprint(inputs, [logical_path(tools), tools_id, logical_path(sdk), sdk_id,
                               args.arch, args.config, bootstrap, deployment, version, number])
    directory = BUILD_ROOT / f'{args.config}-{args.arch}-{key[:20]}'
    cache = directory / 'module-cache'
    cache.mkdir(parents=True, exist_ok=True)
    return BuildEnv(ROOT, directory, sdk, tools, args.arch, bootstrap, deployment, version, number,
                    args.config, key, args.jobs, cache)


def main(argv=None):
    parser = argparse.ArgumentParser(description='Apelin 真机增量编译，仅生成模块和对象文件')
    parser.add_argument('command', choices=('graph', 'doctor', 'build'))
    parser.add_argument('--target', action='append', choices=PRODUCTS, help='可重复指定，默认全部')
    parser.add_argument('--config', choices=('debug', 'release'), default='debug')
    parser.add_argument('--arch', choices=('arm64', 'arm64e'), default='arm64')
    parser.add_argument('-j', '--jobs', type=int, default=2, choices=range(1, 17))
    args = parser.parse_args(argv)
    targets = args.target or list(PRODUCTS)
    graph = build_graph(args.config)
    version, number, deployment = configuration()
    print(f'Apelin {version}/{number}，iOS {deployment}+，{len(pins())} 项固定依赖')
    errors = dependency_errors(graph, targets)
    if args.command == 'graph':
        for name in targets:
            print(name, '→', ', '.join(graph.executables[name].deps))
        if errors:
            print('未解析的依赖共', len(errors), '项，详见 doctor')
        return 0
    errors.extend(tool_errors(os.environ))
    if errors:
        print('\n'.join(errors), file=sys.stderr)
        return 2
    if args.command == 'doctor':
        print('所选目标的本地依赖与编译工具初检通过')
        return 0
    BUILD_ROOT.mkdir(parents=True, exist_ok=True)
    with (BUILD_ROOT / 'compile.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        env = build_environment(args)
        overlay = ensure_sdk_overlay(env)
        graph = build_graph(args.config, overlay)
        engine = BuildEngine(env, graph, overlay)
        built = engine.build_targets(targets)
        print(f'已处理 {len(built)} 个目标，输出位于 {env.rel(env.build_dir)}')
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, CompileError, subprocess.SubprocessError) as error:
        sys.exit(f'编译检查失败，{error}')
