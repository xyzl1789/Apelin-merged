import Darwin
import Foundation
import XCTest
@testable import ApelinProtocol

final class ControlDirectoryTests: XCTestCase {
    func testSharedPaths() {
        let root = "/var/containers/Bundle/Application/.jbroot-0102030405060700"
        let home = root + "/var/mobile"
        XCTAssertEqual(PluginPaths.socketPath(home: "/private" + home + "/"), home + "/.l.501/plugin-host.sock")
        XCTAssertLessThan(PluginPaths.socketPath(home: home).utf8.count, MemoryLayout.size(ofValue: sockaddr_un().sun_path))
        XCTAssertEqual(PluginPaths.lockPath(home: "/var/mobile"), "/var/mobile/.l.501/plugin-host.lock")
        XCTAssertEqual(PluginPaths.socketDirectory(uid: 501), ApelinControlDirectory.path())
    }

    func testOnlyRemoveStoppedOwnedInstance() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: base) }
        let path = base.path
        let uid = geteuid()
        let lock = path + "/singleton.lock"
        let fd = open(lock, O_CREAT | O_EXCL | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        func remove() -> Bool { ApelinControlDirectory.removeLegacy(at: path, uid: uid, pet: true) }
        XCTAssertFalse(remove())
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        let foreign = path + "/unrelated"
        XCTAssertTrue(fm.createFile(atPath: foreign, contents: Data()))
        XCTAssertFalse(remove())
        try fm.removeItem(atPath: foreign)
        XCTAssertEqual(symlink(lock, path + "/control.sock"), 0)
        XCTAssertFalse(remove())
        XCTAssertEqual(unlink(path + "/control.sock"), 0)
        XCTAssertTrue(remove())
        XCTAssertFalse(fm.fileExists(atPath: path))
    }
}
