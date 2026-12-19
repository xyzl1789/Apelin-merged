#!/usr/bin/env python3
"""暂存与已安装服务端匹配的 Frida Python 绑定；不写系统目录，不导入原生扩展。"""
import argparse
import glob
import importlib.util
import json
import os
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import zipfile
from pathlib import PurePosixPath
from urllib.parse import urlparse

UIKIT = b"/System/Library/Frameworks/UIKit.framework/UIKit"
WEAK_NAMES = {"_NSZeroRect"}
DYLIB_CMDS = {0xC, 0x20, 0x8000001F, 0x80000018, 0x80000023}
LC_BUILD_VERSION = 0x32
LC_DYLD_INFO, LC_DYLD_INFO_ONLY = 0x22, 0x80000022
LC_DYLD_CHAINED_FIXUPS = 0x80000034
LC_LOAD_WEAK_DYLIB = 0x80000018
MAX_BYTES = 256 * 1024 * 1024


def require(ok, message):
    if not ok:
        raise ValueError(message)


def uleb(b, i, end):
    value = shift = 0
    for _ in range(10):
        require(i < end, "绑定整数越界")
        byte = b[i]
        i += 1
        value |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return value, i
        shift += 7
    raise ValueError("绑定整数过长")


def weaken(b, off, size, ordinals, names):
    require(0 <= off <= len(b) and 0 <= size <= len(b) - off, "绑定数据越界")
    i, end, ordinal, symbol, name, hits = off, off + size, 0, None, None, set()
    while i < end:
        here = i
        op, imm = b[i] & 0xF0, b[i] & 0x0F
        i += 1
        if op == 0x10:
            ordinal = imm
        elif op == 0x20:
            ordinal, i = uleb(b, i, end)
        elif op == 0x30:
            ordinal = (imm | -16) if imm else 0
        elif op == 0x40:
            symbol = here
            stop = b.find(0, i, end)
            require(stop >= 0, "符号名称缺少结束字节")
            name = bytes(b[i:stop]).decode("utf-8")
            i = stop + 1
        elif op == 0x60:
            _, i = uleb(b, i, end)
        elif op in (0x70, 0x80):
            _, i = uleb(b, i, end)
        elif op in (0x90, 0xA0, 0xB0, 0xC0):
            if symbol is not None and (ordinal in ordinals or name in names):
                hits.add(symbol)
            if op == 0xA0:
                _, i = uleb(b, i, end)
            elif op == 0xC0:
                _, i = uleb(b, i, end)
                _, i = uleb(b, i, end)
        elif op == 0x00:
            ordinal, symbol, name = 0, None, None
        elif op == 0x50:
            pass
        else:
            raise ValueError("不支持的绑定指令 0x%02x，偏移 %d" % (op, here))
    for position in hits:
        b[position] |= 1
    return sorted(hits)


def write_dylib(b, off, size, name_offset, cmd, path):
    raw = path + b"\0"
    require(name_offset + len(raw) <= size, "框架路径超过原命令空间")
    struct.pack_into("<I", b, off, cmd)
    b[off + name_offset:off + size] = raw.ljust(size - name_offset, b"\0")


def patch_macho(data):
    # 在私有副本上完整检查，任何错误都不修改调用者交来的字节。
    b = bytearray(data)
    require(32 <= len(b) <= MAX_BYTES, "Mach-O 大小不支持")
    magic, cpu = struct.unpack_from("<Ii", b, 0)
    require(magic == 0xFEEDFACF and cpu == 0x0100000C, "只支持薄 arm64 Mach-O")
    count, command_bytes = struct.unpack_from("<II", b, 16)
    require(count <= command_bytes // 8 and command_bytes <= len(b) - 32, "加载命令表越界")
    end, off, commands = 32 + command_bytes, 32, []
    for _ in range(count):
        require(off + 8 <= end, "加载命令头越界")
        cmd, size = struct.unpack_from("<II", b, off)
        require(size >= 8 and size % 8 == 0 and size <= end - off, "加载命令长度非法")
        require(cmd != LC_DYLD_CHAINED_FIXUPS, "wheel 使用链式 fixups，需更新适配器")
        commands.append((cmd, off, size))
        off += size
    require(off == end, "加载命令数量与长度不一致")
    ordinal, weak_ordinals, info, log, platforms = 0, set(), None, [], 0
    for cmd, off, size in commands:
        if cmd == LC_BUILD_VERSION:
            require(size >= 24, "平台命令被截断")
            platforms += 1
            struct.pack_into("<II", b, off + 8, 2, 0x000C0000)
            log.append("平台标记改为 iOS 12.0")
        elif cmd in DYLIB_CMDS:
            require(size >= 24, "框架命令被截断")
            ordinal += 1
            name_offset = struct.unpack_from("<I", b, off + 8)[0]
            require(24 <= name_offset < size, "框架名称偏移非法")
            stop = b.find(0, off + name_offset, off + size)
            require(stop >= 0, "框架路径缺少结束字节")
            name = bytes(b[off + name_offset:stop]).decode("utf-8")
            if "/AppKit.framework/" in name:
                weak_ordinals.add(ordinal)
                write_dylib(b, off, size, name_offset, LC_LOAD_WEAK_DYLIB, UIKIT)
                log.append("AppKit 改为弱链接 UIKit")
            else:
                new = re.sub(r"(\.framework)/Versions/[A-Za-z]/", r"\1/", name)
                if new != name:
                    write_dylib(b, off, size, name_offset, cmd, new.encode())
                    log.append("移除框架 Versions 路径")
        elif cmd in (LC_DYLD_INFO, LC_DYLD_INFO_ONLY):
            require(size >= 48 and info is None, "绑定信息命令非法或重复")
            info = off
    require(platforms == 1, "必须存在唯一的平台版本命令")
    require(info is not None or not weak_ordinals, "AppKit 导入缺少可处理的绑定信息")
    if info is not None:
        bind_off, bind_size, _, _, lazy_off, lazy_size = struct.unpack_from("<IIIIII", b, info + 16)
        hits = weaken(b, bind_off, bind_size, weak_ordinals, WEAK_NAMES)
        hits += weaken(b, lazy_off, lazy_size, weak_ordinals, WEAK_NAMES)
        log.append("弱化导入标记：%d" % len(hits))
    data[:] = b
    return log


def server_path():
    candidates = [shutil.which("frida-server")]
    for prefix in (sys.prefix, os.path.dirname(os.path.dirname(os.path.realpath(sys.executable))), "/usr"):
        candidates.append(os.path.join(prefix, "sbin", "frida-server"))
    for path in candidates:
        if path and os.path.isfile(path) and os.access(path, os.X_OK):
            return os.path.realpath(path)
    raise ValueError("没有找到 frida-server；请先安装 Frida 软件包")


def version_string(value):
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:[A-Za-z0-9.+-]*)", value) is not None, "服务端版本格式非法")
    return value


def validate_target(value):
    require(value and "\0" not in value, "暂存路径为空或含 NUL")
    root = os.path.realpath(tempfile.gettempdir())
    raw = os.path.abspath(value)
    parent = os.path.realpath(os.path.dirname(raw))
    name = os.path.basename(raw)
    require(parent == root and name.startswith("apelin-frida-") and name != "apelin-frida-", "目标必须是临时根目录下以 apelin-frida- 开头的新目录")
    target = os.path.join(parent, name)
    require(not os.path.lexists(target), "暂存目标已经存在；不覆盖、不递归清理")
    return target


def extract_wheel(path, target):
    with zipfile.ZipFile(path) as archive:
        members = archive.infolist()
        require(len(members) <= 4096 and sum(m.file_size for m in members) <= MAX_BYTES, "wheel 内容过大")
        names, roots = set(), set()
        for member in members:
            raw = member.filename
            parts = PurePosixPath(raw).parts
            mode = member.external_attr >> 16
            kind = stat.S_IFMT(mode)
            require(parts and not raw.startswith("/") and "\\" not in raw and "\0" not in raw and ".." not in parts, "wheel 包含越界路径")
            require(kind in (0, stat.S_IFREG, stat.S_IFDIR), "wheel 包含链接或特殊文件")
            normalized = raw[:-1] if member.is_dir() else raw
            require(normalized == str(PurePosixPath(raw)), "wheel 包含非规范路径")
            require(normalized not in names, "wheel 包含重复路径")
            names.add(normalized)
            roots.add(parts[0])
            require(parts[0] == "frida" or re.fullmatch(r"frida-[A-Za-z0-9.+_-]+\.dist-info", parts[0]), "wheel 包含不允许的顶层成员")
        require("frida" in roots and len(roots) == 2, "wheel 缺少唯一版本元数据或模块")
        archive.extractall(target)
    so = os.path.join(target, "frida", "_frida.abi3.so")
    require(os.path.isfile(so) and not os.path.islink(so), "wheel 缺少原生绑定")
    return so


def ensure_pip_and_deps(index_url):
    pip = [sys.executable, "-m", "pip", "--disable-pip-version-check"]
    if importlib.util.find_spec("pip") is None:
        subprocess.check_call([sys.executable, "-m", "ensurepip", "--user"])
    if sys.version_info < (3, 11) and importlib.util.find_spec("typing_extensions") is None:
        command = pip + ["install", "--no-cache-dir", "--user", "typing_extensions"]
        if index_url:
            command += ["-i", index_url]
        subprocess.check_call(command)


def download_wheel(version, index_url, directory):
    v = sys.version_info
    command = [sys.executable, "-m", "pip", "--disable-pip-version-check", "download", "frida==" + version,
               "--no-cache-dir", "--no-deps", "--only-binary=:all:", "--platform", "macosx_11_0_arm64",
               "--python-version", "%d%d" % (v.major, v.minor), "--implementation", "cp", "--abi", "abi3", "-d", directory]
    if index_url:
        command += ["-i", index_url]
    subprocess.check_call(command)
    wheels = glob.glob(os.path.join(directory, "frida-*.whl"))
    require(len(wheels) == 1, "下载结果不是唯一 wheel")
    return wheels[0]


def main():
    parser = argparse.ArgumentParser(description="仅暂存 Frida 绑定；系统安装必须另行明确授权")
    parser.add_argument("--check", action="store_true", help="只查询环境，不导入或安装模块")
    parser.add_argument("--version", help="默认读取本机 frida-server 版本")
    parser.add_argument("--index-url", help="可选 HTTPS PyPI 镜像")
    parser.add_argument("--target", help="临时根目录下全新的 apelin-frida- 前缀目录")
    args = parser.parse_args()
    if args.check:
        server = server_path()
        print(json.dumps({"python": sys.version.split()[0], "pip": importlib.util.find_spec("pip") is not None,
                          "ldid": shutil.which("ldid"), "server": server,
                          "serverVersion": subprocess.check_output([server, "--version"], text=True, timeout=15).strip()}, ensure_ascii=False))
        return
    require(args.target, "必须指定 --target")
    target = validate_target(args.target)
    require(os.geteuid() != 0, "暂存步骤必须以 mobile 执行，不能用 root")
    if args.index_url:
        mirror = urlparse(args.index_url)
        require(mirror.scheme == "https" and mirror.hostname and not mirror.username and not mirror.password, "镜像必须是无凭据的 HTTPS 地址")
    server_version = version_string(subprocess.check_output([server_path(), "--version"], text=True, timeout=15).strip())
    version = version_string(args.version) if args.version else server_version
    require(version == server_version, "指定版本与本机 frida-server 不一致；不下载或修改依赖")
    require(shutil.which("ldid"), "缺少 ldid；不下载或安装绑定")
    os.mkdir(target, 0o700)
    ensure_pip_and_deps(args.index_url)
    # 只删除本次 tempfile 创建的下载目录，不删除调用者指定的输出目录。
    with tempfile.TemporaryDirectory(prefix=".download-", dir=target) as directory:
        wheel = download_wheel(version, args.index_url, directory)
        so = extract_wheel(wheel, target)
        with open(so, "rb") as source:
            data = bytearray(source.read(MAX_BYTES + 1))
        for line in patch_macho(data):
            print("适配：", line)
        with open(so, "wb") as output:
            output.write(data)
        os.chmod(so, 0o755)
        subprocess.check_call(["ldid", "-S", so])
    print("暂存完成（尚未安装或验证导入）：", target, "版本：", version)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.SubprocessError, zipfile.BadZipFile) as error:
        raise SystemExit("Frida 暂存失败：" + str(error))