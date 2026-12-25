"""构建包管理的静态边界检查，不打开或删除设备构建包。"""
from pathlib import Path

ui = Path(__file__).resolve().parents[2] / 'Apelin/Interface'
settings = ui / 'Settings/Storage'
parent = (settings / 'StorageController.swift').read_text()
page = (settings / 'StorageBuildsController.swift').read_text()
model = (ui / 'Projects/Distribution/DistributionPackages.swift').read_text()
assert '.builds' not in parent.split('static let purgeable:', 1)[1].splitlines()[0]
assert 'push(page)' in parent and 'measure(.builds, children: false)' in parent
assert 'storagePurge' not in page and 'removeItem' not in page
assert 'Dictionary(grouping: packages, by: \\.projectID)' in page
assert 'Set(packages.map(\\.artifactID))' in page
assert page.index('packages.filter') < page.index('presentConfirmation(') < page.index('removeLocal(targets)')
inspect = model.split('private static func inspect(', 1)[1].split('private static func openDirectory', 1)[0]
assert inspect.count('unlinkat(') == 2 and 'removeItem' not in inspect
assert 'unlinkat(container, filename, 0)' in inspect and 'unlinkat(records, recordName, 0)' in inspect
before = inspect.split('unlinkat(', 1)[0]
for guard in ['record.artifactID == id', 'record.buildID == id', 'UUID(uuidString: record.projectID)',
              'CanonicalPath.resolve(recordPath)', 'canonical == work + "/package/" + filename',
              '["deb", "ipa", "apk"].contains(format)', 'filename.hasSuffix("." + format)',
              'O_NOFOLLOW', 'AT_SYMLINK_NOFOLLOW', 'info.st_nlink == 1', 'info.st_mode & S_IFMT == S_IFREG',
              'record.byteCount == info.st_size', 'sha256(ofFileAt: filename, relativeTo: container) == record.digest',
              'case .list: return item', 'expected == item', 'recordDigest: Data(SHA256.hash(data: data))',
              'unchanged(metadata, in: records', 'unchanged(info, in: container']:
    assert guard in before, guard
print('构建包静态边界检查通过')
