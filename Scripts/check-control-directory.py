"""检查移动用户控制目录的跨语言路径约定。"""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def check():
    shared = (ROOT / 'Packages/ApelinKit/Sources/ApelinProtocol/ControlDirectory.swift').read_text()
    objc = (ROOT / 'Apelin/PetHUD/LPControl.m').read_text()
    transport = (ROOT / 'Shared/PetControl/PetControl.c').read_text()
    for name in ['pet-hud.sock', 'pet-hud.lock']:
        assert name in shared and name in transport, name
    assert 'token = ".l"' in shared and 'var/mobile/.l.501' in objc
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
            path = prefix + '/var/mobile/.l.501/' + name
            assert len(path.encode()) + 1 <= 104, path
    print('控制目录路径、端点名称、临时目录与清理边界检查通过')


if __name__ == '__main__':
    check()
