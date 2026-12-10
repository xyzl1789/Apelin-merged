#!/usr/bin/env python3
"""核对测试版身份与打包路径；不替代完整编译和真机验收。"""
import argparse
import json
import plistlib
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
IDENTITY = 'com.xyzl.idetest'


def read(path):
    return (ROOT / path).read_text(encoding='utf-8')


def require(value, message):
    if not value:
        raise SystemExit('失败：' + message)


def plist(path):
    return plistlib.loads((ROOT / path).read_bytes())


def source_checks():
    control = read('Packaging/DEBIAN/control')
    require('Package: ' + IDENTITY + '\n' in control, '包标识')
    require('Name: Apelin 测试版\n' in control, '显示名称')
    app = plist('Packaging/Luros.entitlements')
    widget = plist('Packaging/LurosWidgets.entitlements')
    require(app.get('application-identifier') == IDENTITY, '应用签名身份')
    for entry in (app, widget):
        require(entry.get('com.apple.security.application-groups') == ['group.' + IDENTITY], '共享组隔离')
    require(app.get(IDENTITY + '.client') is True, '客户端鉴权标记')
    require(app.get('com.apple.security.exception.mach-lookup.global-name') == [IDENTITY + '.service'], '应用服务查找')
    launch = plist('Packaging/com.xyzl.idetest.daemon.plist')
    require(launch.get('Label') == IDENTITY + '.daemon', '后台服务标签')
    require(launch.get('ProgramArguments', [None])[0] == '@PREFIX@/usr/libexec/apelintestd', '后台程序安装路径')
    require(launch.get('MachServices', {}).get(IDENTITY + '.service') is True, '后台服务名')
    require(not launch.get('KeepAlive') and not launch.get('RunAtLoad'), '后台按需启动')
    protocol = read('Shared/Protocol/AppProtocol.swift')
    require('/Applications/ApelinTest.app/Luros' in protocol, '鉴权可执行文件路径')
    for relative in ['Lurosd/Session/Notice/PetHUDSupervisor.swift', 'Lurosd/Session/Plugin/PluginHostSupervisor.swift']:
        if (ROOT / relative).exists():
            require('/Applications/ApelinTest.app/Luros' in read(relative), relative + '子角色路径')
    for relative in ['Packages/LurosKit/Sources/LurosCore/DataFolder.swift', 'Packages/LurosAgent/Sources/LurosAgent/Paths/LurosDataRoot.swift', 'Packaging/DEBIAN/postinst']:
        require(IDENTITY in read(relative), relative + '数据身份')
    for worker, suffix in [('agent', 'agent'), ('environment', 'git'), ('diagnostics', 'device-passcode')]:
        ent = plist('Packaging/Workers/apelintest-' + worker + '.entitlements')
        require(IDENTITY + '.' + suffix in ent.get('keychain-access-groups', []), worker + '独立凭据组')
    pbx = read('Luros.xcodeproj/project.pbxproj')
    require(pbx.count('PRODUCT_NAME = ApelinTest;') == 2, '应用产品名')
    require(pbx.count('EXECUTABLE_NAME = Luros;') == 2, '内部可执行文件名')
    require(pbx.count('PRODUCT_MODULE_NAME = Luros;') == 2, '保留模块兼容')
    require(plist('Luros/Resources/Info.plist').get('CFBundleDisplayName') == 'Apelin 测试版', '桌面显示名')
    policy = read('Lurosd/Session/Install/ManagedPackagePolicy.swift')
    require('"wiki.qaq.apelin"' in policy, '正式版包保护')
    require('"var/lib/apelin"' in read('Lurosd/Session/Files/ProtectedEditPolicy.swift'), '正式版记录保护')
    wire = read('Packages/IrisinKit/Sources/IrisinProtocol/Wire/IrisinWire.swift')
    require('"/var/lib/apelintest/install-transactions"' in wire and '"/var/log/apelintest-install.log"' in wire, '嵌入安装器记录隔离')
    require('InstallerRunner.luros(' in read('Lurosd/Session/Install/InstallerMode.swift'), '嵌入安装器原有API')
    panel_path = ROOT / 'Luros/Interface/Plugins/PluginWebPanelController.swift'
    if panel_path.exists():
        panel = read(str(panel_path.relative_to(ROOT)))
        require('window.luros = {' in panel and '--luros-bg' in panel and 'window.apelintest' not in panel, '上游插件公开接口兼容')
    audit = read('Scripts/audit-objc-selectors.py')
    require('module_of(record["name"]).lower().startswith("luros")' in audit, '内部模块仍纳入selector审计')
    for relative, domains in [('Packages/LurosKit/Sources/LurosProject/Extensions/Templates.swift', ['luros.template']), ('Packages/LurosKit/Sources/LurosProject/Project/ApprovalDigests.swift', ['luros.build', 'luros.packaging'])]:
        for domain in domains:
            require('"' + domain + '"' in read(relative), '摘要协议兼容：' + domain)
    for name in ['Project', 'Applications', 'Transfer']:
        require('case apelintest = "luros"' in read('Packages/LurosKit/Sources/LurosProtocol/Operations/' + name + '.swift'), '既有编码值：' + name)
    make = read('Makefile')
    require('ApelinTest.app' in make and 'apelintestd' in make, '构建产品引用')
    for path in list((ROOT / 'Packaging').rglob('*.plist')) + list((ROOT / 'Packaging').rglob('*.entitlements')):
        plistlib.loads(path.read_bytes())
    for path in list((ROOT / 'Luros/Resources').rglob('*.xcstrings')) + list((ROOT / 'Widgets').rglob('*.xcstrings')):
        json.loads(path.read_text())
    # 只扫描可执行源码，不扫描版权、链接、历史说明及JSON录制夹具。
    needles = [r'/Applications/Luros(?:Dev)?\.app', r'/usr/(?:libexec|share|lib)/luros(?:d|/|\b)', r'/var/lib/luros\b']
    for base in ['Luros', 'Lurosd', 'Shared', 'Workers', 'Packages']:
        for path in (ROOT / base).rglob('*'):
            if not path.is_file() or path.suffix not in ['.swift', '.m', '.h', '.c']:
                continue
            if any(part in ['.build', 'IrisinKit', 'Runestone', 'Fixtures'] for part in path.parts) or path.name == 'EmbeddedSchemas.swift':
                continue
            text = path.read_text(errors='replace')
            code = re.sub(r'//[^\n]*|/\*[\s\S]*?\*/', '', text)
            for needle in needles:
                require(not re.search(needle, code), str(path.relative_to(ROOT)) + '仍引用旧安装路径')
    print('通过：应用、服务、凭据、数据与构建路径的测试版身份一致。')


def packages_checks(folder):
    packages = sorted(Path(folder).glob('*.deb'))
    require(packages, '没有软件包')
    flavors = set()
    for deb in packages:
        fields = subprocess.check_output(['dpkg-deb', '-f', str(deb), 'Package', 'Architecture'], text=True)
        require('wiki.qaq.apelin' not in fields, '软件包占用正式版身份')
        if re.search(r'(?:Package: )?com\.xyzl\.idetest\n', fields):
            contents = subprocess.check_output(['dpkg-deb', '-c', str(deb)], text=True)
            require('/Applications/ApelinTest.app/Luros' in contents, '包内缺少测试版应用')
            require('/usr/libexec/apelintestd' in contents, '包内缺少独立后台')
            require('/Applications/Apelin.app' not in contents, '包内容覆盖正式版')
            require('/var/lib/apelin/' not in contents, '包内容覆盖正式版记录')
            if 'iphoneos-arm64e' in fields:
                flavors.add('roothide')
            elif 'iphoneos-arm64' in fields:
                flavors.add('rootless')
    require(flavors == {'roothide', 'rootless'}, '主应用未同时包含两个引导环境的产物')
    print('通过：两个引导环境的软件包安装路径与正式版隔离。')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--packages')
    args = parser.parse_args()
    source_checks()
    if args.packages:
        packages_checks(args.packages)
