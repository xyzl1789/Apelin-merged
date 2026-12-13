import Darwin
import Foundation
import XCTest
@testable import ApelinProtocol

final class ControlDirectoryTests: XCTestCase {
    func testApelinAndLurosUseSeparateEndpoints() {
        for root in ["", "/var/containers/Bundle/Application/.jbroot-0102030405060700",
                     "/var/mobile/Containers/Shared/AppGroup/.jbroot-0102030405060700"] {
            let home = root + "/var/mobile"
            let directory = home + "/.apln.501"
            let upstream = home + "/.l.501"
            XCTAssertEqual(ApelinControlDirectory.path(home: home), directory)
            XCTAssertNotEqual(PluginPaths.socketDirectory(home: home), upstream)
            XCTAssertEqual(PluginPaths.socketPath(home: "/private" + home + "/"), directory + "/plugin-host.sock")
            XCTAssertEqual(PluginPaths.lockPath(home: home), directory + "/plugin-host.lock")
            for name in [ApelinControlDirectory.pluginHostSocketName, ApelinControlDirectory.petHUDSocketName] {
                XCTAssertLessThan((directory + "/" + name).utf8.count, MemoryLayout.size(ofValue: sockaddr_un().sun_path))
            }
        }
        XCTAssertEqual(PluginPaths.socketDirectory(uid: 501), ApelinControlDirectory.path())
        XCTAssertNotEqual(PluginPaths.socketDirectory(uid: 501), PluginPaths.socketDirectory(uid: 502))
    }

    func testDisabledPluginsCannotRestoreSlotsFromOldSnapshot() {
        var registry = PluginRegistryState()
        registry.upsert(PluginStateEntry(id: "sample.off", enabled: false))
        registry.upsert(PluginStateEntry(id: "sample.on", enabled: true))
        let commands = ["sample.on", "sample.off", "sample.unknown"].map {
            PluginSlashCommandItem(pluginID: $0, name: "help", description: "测试")
        }
        let old = PluginUISlotsSnapshot(commands: commands, latestPresent: PluginUIPresentDirective(pluginID: "sample.off", kind: "alert"))
        let current = old.restrictingToEnabledPlugins(in: registry)
        XCTAssertEqual(current.commands.map(\.pluginID), ["sample.on"])
        XCTAssertNil(current.latestPresent)
        registry.upsert(PluginStateEntry(id: "sample.on", enabled: false))
        XCTAssertEqual(old.restrictingToEnabledPlugins(in: registry), .empty)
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
