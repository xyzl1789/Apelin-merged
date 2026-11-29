#!/usr/bin/env python3
"""真实协议验收 ObjC 头文件附件：自有样本、畸形输入、链式指针和输出容量。"""
import argparse
import array
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import select
import shutil
import socket
import struct
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
EXT = ROOT / 'Extensions/AgentTools/ReverseAnalysis'
CACHE = ROOT / 'build/reverse-analysis'
sys.path.insert(0, str(ROOT / 'Tests/ReverseAnalysis'))
from build_native import environment
from objc_macho_fixture import image


def inside(value):
    path = Path(value).resolve()
    if not path.is_relative_to(ROOT) or path == ROOT:
        raise RuntimeError('测试读写目录必须位于项目内且不能是项目根')
    return path


def run(args, env):
    result = subprocess.run(args, cwd=ROOT, env=env, capture_output=True, text=True, timeout=120)
    if result.returncode:
        raise RuntimeError('检查命令失败：' + result.stderr[-6000:])
    return result


def prepare(runtime, engine):
    runtime.mkdir(parents=True, exist_ok=True)
    (runtime / 'tmp').mkdir(exist_ok=True)
    descriptors = (EXT / 'Descriptors.json').read_bytes()
    (runtime / 'Descriptors.inc').write_text('static const unsigned char RADescriptors[] = {' + ','.join(map(str, descriptors)) + '};\n')
    env = environment()
    args = ['reverse-cc', '-arch', 'arm64', '-O2', '-fobjc-arc', '-fblocks', '-Wall', '-Wextra', '-Werror', '-Wno-deprecated-declarations',
            '-I' + str(runtime.relative_to(ROOT)), '-framework', 'Foundation']
    args += [str((EXT / 'Sources' / name).relative_to(ROOT)) for name in ('Analysis.m', 'Server.m', 'main.m')]
    args += ['-o', str((runtime / 'xyzl-reverse-analysis').relative_to(ROOT))]
    run(args, env)  # 包装器在每次链接后签名。
    for name in ('xyzl-reverse-worker', 'data-sha256.json'):
        shutil.copyfile(engine / name, runtime / name)
    (runtime / 'xyzl-reverse-worker').chmod(0o755)
    shutil.copytree(engine / 'sleigh', runtime / 'sleigh', dirs_exist_ok=True)
    return env


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--runtime', default='build/reverse-analysis/objc-headers/runtime')
    parser.add_argument('--engine-runtime', default='build/reverse-analysis/distribution/native-v2/arm64e/runtime')
    args = parser.parse_args()
    runtime, engine = inside(args.runtime), inside(args.engine_runtime)
    if runtime == engine:
        raise RuntimeError('测试目录不能覆盖引擎源目录')
    env = prepare(runtime, engine)
    os.environ['RA_RUNTIME'] = str(runtime)
    from verify_extension import Client, native
    report = {'real_fixtures': [], 'relative_methods': [], 'chained_formats': [], 'rejections': 0}
    output = runtime.parent / 'results'
    output.mkdir(exist_ok=True)
    sample_hashes = {}

    def fixture_file(name, data):
        path = output / name
        path.write_bytes(data)
        sample_hashes[path] = hashlib.sha256(data).hexdigest()
        return path

    def export(client, path, arch='arm64', attach=False):
        references = None
        binary = native(path)
        if attach:
            with path.open('rb') as source:
                client.attach('objc-input', [source.fileno()])
            references = [{'id': 'objc-input', 'argument': 'binary', 'byteCount': path.stat().st_size}]
            binary = 'descriptor-only'
        identifier = client.start('dump_objc_headers', arch, attachments=references, binary=binary)
        response = client.receive()
        assert response.get('requestID') == identifier and response['type'] == 'result', response
        assert [block['type'] for block in response['content']] == ['text', 'attachment'], response
        summary = json.loads(response['content'][0]['text'])
        reference = response['content'][1]
        assert 'header' not in summary and reference['name'].endswith('.h') and reference['mimeType'] == 'text/x-objcsrc'
        assert select.select([client.socket], [], [], 2)[0], '没有发送输出描述符'
        payload, controls, flags, _ = client.socket.recvmsg(129, socket.CMSG_SPACE(64 * array.array('i').itemsize))
        descriptors = []
        for level, kind, value in controls:
            if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                received = array.array('i'); received.frombytes(value); descriptors += received.tolist()
        try:
            assert not flags and payload.decode() == reference['id'] and len(descriptors) == 1
            fd = descriptors[0]
            info = os.fstat(fd)
            assert info.st_nlink == 0 and info.st_size == reference['byteCount'] == summary['file']['byteCount']
            assert fcntl.fcntl(fd, fcntl.F_GETFL) & os.O_ACCMODE == os.O_RDONLY
            try:
                os.pwrite(fd, b'!', 0)
            except OSError as error:
                assert error.errno in (errno.EBADF, errno.EACCES)
            else:
                raise AssertionError('导出附件可以被写入')
            header = bytearray()
            while True:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                header.extend(chunk)
            assert len(header) == info.st_size
        finally:
            for fd in descriptors:
                os.close(fd)
        assert summary['meta']['sha256'] == hashlib.sha256(path.read_bytes()).hexdigest()
        assert not client.pids, '头文件导出不应启动分析工作进程'
        return summary, bytes(header), response

    def reject(client, path, code='invalidArguments', **extra):
        result = client.reject(code, 'dump_objc_headers', binary=native(path), **extra)
        assert not select.select([client.socket], [], [], 0)[0], '失败响应不应留下输出描述符'
        report['rejections'] += 1
        return result

    with Client() as client:
        assert 'dump_objc_headers' in client.hello['tools']
        baseline_body = None
        for arch in ('arm64', 'arm64e'):
            for mode in ('classic', 'chained'):
                path = output / ('fixture-' + arch + '-' + mode)
                command = ['reverse-cc', '-arch', arch, '-fobjc-arc', '-fblocks', '-dynamiclib', '-O1', '-Wl,' + ('-no_fixup_chains' if mode == 'classic' else '-fixup_chains'), '-framework', 'Foundation',
                           'Tests/ReverseAnalysis/objc_fixture.m', '-o', str(path.relative_to(ROOT))]
                run(command, env)
                sample_hashes[path] = hashlib.sha256(path.read_bytes()).hexdigest()
                summary, header, _ = export(client, path, arch)
                text = header.decode()
                for wanted in ('@interface RASampleParent : NSObject', '@interface RASampleSubject : RASampleParent <RASampleProtocol>', '@interface NSObject (RASampleDebug)', '@protocol RASampleProtocol <RASampleBase>', '@optional', 'notify:', '+ (BOOL)available;', 'getter=isReady', '@property (class, readonly, nonatomic)', 'add:(long long)arg0 to:(long long)arg1;', 'debugName', 'Block'):
                    assert wanted in text, (wanted, text)
                assert summary['data']['classes'] == 2 and summary['data']['categories'] == 1 and summary['data']['protocols'] == 2, summary
                assert summary['data']['methods'] >= 15 and summary['data']['properties'] >= 5
                assert summary['data']['warnings'] and not summary['data']['declarations_complete']
                saved = output / ('dump-' + arch + '-' + mode + '.h'); saved.write_bytes(header)
                run(['clang', '-arch', arch, '-fobjc-arc', '-fblocks', '-fsyntax-only', '-x', 'objective-c-header', str(saved.relative_to(ROOT))], env)
                again, same, _ = export(client, path, arch, attach=True)
                assert same == header and again['data'] == summary['data']
                body = text[text.index('#pragma once'):]
                if baseline_body is None:
                    baseline_body = body
                assert body == baseline_body, '双架构与重定位模式的声明内容不一致'
                report['real_fixtures'].append({'arch': arch, 'mode': mode, 'counts': summary['data'], 'bytes': len(header), 'path_equals_attachment': True, 'syntax_checked': True})
        for direct in (False, True):
            data, _ = image(small=True, direct=direct)
            path = fixture_file('relative-' + str(int(direct)), data)
            summary, header, _ = export(client, path)
            assert summary['data']['methods'] == 2 and b'- (void)m00000_' in header
            report['relative_methods'].append({'direct_selectors': direct, 'methods': 2})
        for fmt in (1, 2, 6, 9, 12):
            arch = 'arm64' if fmt in (2, 6) else 'arm64e'
            data, fields = image(chain_format=fmt, arch=arch)
            path = fixture_file('chain-' + str(fmt), data)
            summary, header, _ = export(client, path, arch)
            assert b'@interface RASynthetic : NSObject' in header and summary['data']['methods'] == 2
            report['chained_formats'].append(fmt)
        data, fields = image()
        normal = fixture_file('synthetic-valid', data)
        for key, offset, value, code in (
                ('section-size', 104 + 40, 7, 'invalidArguments'),
                ('ro-pointer', fields['class'] + 32, 0xfffffffffffffff8, 'invalidArguments'),
                ('method-count', fields['methods'] + 4, 100001, 'resultTooLarge')):
            malformed = bytearray(data)
            struct.pack_into('<I' if key == 'method-count' else '<Q', malformed, offset, value)
            reject(client, fixture_file('invalid-' + key, malformed), code)
        for extra in ({'address': '0x1'}, {'output': '/tmp/no'}, {'limit': 1}, {'command': '!id'}, {'timeout_seconds': True}, {'arch': 'arm64e'}):
            reject(client, normal, **extra)
        corrupted, fields = image(chain_format=6)
        corrupted = bytearray(corrupted)
        struct.pack_into('<H', corrupted, fields['fixups'] + 28 + 8 + 6, 99)
        reject(client, fixture_file('invalid-chain-format', corrupted))
        encrypted = bytearray(data)
        struct.pack_into('<II', encrypted, 16, 2, 176)
        struct.pack_into('<6I', encrypted, 184, 0x2c, 24, 0, 0, 1, 0)
        reject(client, fixture_file('encrypted', encrypted))
        fat = fixture_file('fat-input', b'\xca\xfe\xba\xbe' + b'\0' * 100)
        reject(client, fat)
        reject(client, normal, 'timeout', timeout_seconds=0.001)
        large, _ = image(count=5000, name_length=80)
        large = fixture_file('large-header-input', large)
        summary, header, response = export(client, large)
        assert len(header) > 256 * 1024 and len(json.dumps(response).encode()) < 8192
        (output / 'large-header.h').write_bytes(header)
        report['large_attachment'] = {'bytes': len(header), 'wire_bytes': len(json.dumps(response).encode()), 'methods': summary['data']['methods']}
        too_large, _ = image(count=43000, name_length=100)
        reject(client, fixture_file('over-header-limit', too_large), 'resultTooLarge')
        export(client, normal)  # 失败后同服务可继续。
    with Client(frame_limit=512) as client:
        reject(client, normal, 'resultTooLarge')
    # 没有附件通道时明确报错，不把头文件塞进 JSON。
    bare_env = env.copy(); bare_env.pop('APELIN_TOOL_ATTACHMENT_FD', None); bare_env['TMPDIR'] = native(runtime / 'tmp')
    child = subprocess.Popen(['./' + str((runtime / 'xyzl-reverse-analysis').relative_to(ROOT))], cwd=ROOT, env=bare_env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        for frame in ({'type': 'hello', 'requestID': 'hello', 'supportedVersions': [1]}, {'type': 'call', 'requestID': 'dump', 'tool': 'dump_objc_headers', 'args': {'binary': native(normal), 'arch': 'arm64'}}):
            child.stdin.write(json.dumps({'protocolVersion': 1, **frame}).encode() + b'\n'); child.stdin.flush()
            assert select.select([child.stdout], [], [], 10)[0]
            result = json.loads(child.stdout.readline())
        assert result['error']['code'] == 'attachmentRejected', result
    finally:
        child.stdin.close()
        try:
            child.wait(timeout=4)
        except subprocess.TimeoutExpired:
            child.kill(); child.wait(); raise
        child.stdout.close(); child.stderr.close()
    report['missing_channel_rejected'] = True
    assert not list((runtime / 'tmp').iterdir()), '匿名临时文件没有清理'
    assert all(hashlib.sha256(path.read_bytes()).hexdigest() == digest for path, digest in sample_hashes.items()), '分析改变了输入'
    report.update({'inputs_unchanged': True, 'sample_never_loaded': True, 'no_analysis_worker': True, 'runtime_installed': False})
    (output / 'report.json').write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
    print('ObjC 头文件协议验收通过：双架构真实样本、相对方法、五种链式指针、只读附件、容量与失败恢复；未安装。', flush=True)


if __name__ == '__main__':
    main()
