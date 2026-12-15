"""检查移动用户控制目录的跨语言路径约定。"""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def check():
    shared = (ROOT / 'Packages/ApelinKit/Sources/ApelinProtocol/ControlDirectory.swift').read_text()
    objc = (ROOT / 'Apelin/PetHUD/LPControl.m').read_text()
    transport = (ROOT / 'Shared/PetControl/PetControl.c').read_text()
    for name in ['pet-hud.sock', 'pet-hud.lock']:
        assert name in shared and name in transport, name
    assert 'token = ".apln"' in shared and objc.count('var/mobile/.apln.501') == 2
    assert '".l"' not in shared and '/.l.' not in shared + objc
    paths = (ROOT / 'Packages/ApelinKit/Sources/ApelinProtocol/Operations/Plugins.swift').read_text().split('public enum PluginSettingType')[0]
    assert 'ApelinControlDirectory.path(home: home, uid: uid)' in paths
    assert paths.count('socketDirectory(home: home, uid: uid)') == 2
    for event in ['changed', 'control', 'pet-actions', 'ui-slots', 'screen-changed']:
        assert f'"com.xyzl.apelin.plugins.{event}"' in paths, event
    for file in ['PluginHostClient', 'PluginHostServer']:
        source = (ROOT / f'Apelin/Plugins/Runtime/{file}.swift').read_text()
        assert 'PluginPaths.socketPath(home: home, uid: uid)' in source or 'home: RoothideRoot.mobileHome(for: Bundle.main.bundlePath)' in source
        assert 'PluginPaths.lockPath(home: home, uid: uid)' in source or file == 'PluginHostClient'
        assert '/.l.' not in source
    executor = (ROOT / 'Apelin/Plugins/Runtime/PluginAppExecutorClient.swift').read_text()
    assert 'PluginPaths.socketPath(home: RoothideRoot.mobileHome(for: Bundle.main.bundlePath), uid: geteuid())' in executor and '/.l.' not in executor
    supervisor = (ROOT / 'Apelind/Session/Plugin/PluginHostSupervisor.swift').read_text()
    for entry in ['lockPath', 'socketPath']:
        assert f'PluginPaths.{entry}(home: home, uid: uid)' in supervisor
    host = (ROOT / 'Apelin/Plugins/Runtime/PluginHostServer.swift').read_text()
    assert 'PluginPaths.lockPath(home: home, uid: uid)' in host
    assert 'dropFirst(8)' in shared and 'substringFromIndex:8' in objc
    for required in ['O_NOFOLLOW', 'O_DIRECTORY', 'AT_SYMLINK_NOFOLLOW', 'flock(fd, LOCK_EX | LOCK_NB)',
                     'held.st_uid == uid', 'S_IFSOCK', 'unlinkat(dir, lock', 'info.st_nlink == 1']:
        assert required in shared, required
    for file in ['Apelind/Session/Plugin/PluginHostSupervisor.swift', 'Apelind/Session/Notice/PetHUDSessionSupervisor.swift']:
        source = (ROOT / file).read_text()
        assert 'ensureTemporaryDirectory(home: home)' in source and '"TMPDIR=" + temporary' in source
        assert 'TMPDIR=/' not in source
    for prefix in ['', '/var/containers/Bundle/Application/.jbroot-' + '0' * 16,
                   '/var/mobile/Containers/Shared/AppGroup/.jbroot-' + '0' * 16]:
        for name in ['pet-hud.sock', 'plugin-host.sock']:
            path = prefix + '/var/mobile/.apln.501/' + name
            assert len(path.encode()) + 1 <= 104, path
    print('控制目录路径、端点名称、临时目录与清理边界检查通过')


if __name__ == '__main__':
    check()
