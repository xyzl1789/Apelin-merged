@testable import ApelinToolchain
import CryptoKit
import Foundation
import Testing

struct RuntimeBrandTests {
    private func sample() throws -> (data: Data, mark: Int, directory: Int, hashes: Int, code: Int) {
        let resources = try #require(Bundle.module.resourceURL)
        let url = resources.appendingPathComponent("Fixtures/input/FixtureCodesigned")
        var image = try MachOImage(Data(contentsOf: url))
        let text = try #require(image.commands.firstIndex {
            $0.kind == 0x19 && (try? $0.bytes.fixedString(8 ..< 24)) == "__TEXT"
        })
        try #require(image.commands[text].bytes.number(64, as: UInt32.self) >= 2)
        // C++ tools have full-width names without a terminating NUL.
        image.commands[text].bytes.replaceSubrange(152 ..< 168, with: Data("__gcc_except_tab".utf8))
        let data = try image.signed(identifier: "runtime-brand-fixture")
        let signed = try MachOImage(data)
        var offset = 32
        var mark: Int?
        for command in signed.commands {
            defer { offset += command.bytes.count }
            guard command.kind == 0x19 else { continue }
            let count = try Int(command.bytes.number(64, as: UInt32.self))
            for index in 0 ..< count {
                let section = 72 + index * 80
                if try command.bytes.fixedString(section ..< section + 16) == "__text" {
                    mark = offset + section + 24
                }
            }
        }
        let signature = try #require(signed.commands.first { $0.kind == 0x1D })
        let start = try Int(signature.bytes.number(8, as: UInt32.self))
        let count = try Int(data.number(start + 8, as: UInt32.self, big: true))
        var directory: Int?
        for index in 0 ..< count where try data.number(start + 12 + index * 8, as: UInt32.self, big: true) == 0 {
            directory = try start + Int(data.number(start + 16 + index * 8, as: UInt32.self, big: true))
        }
        let cd = try #require(directory)
        return try (data, #require(mark), cd, cd + Int(data.number(cd + 16, as: UInt32.self, big: true)), signed.firstContent)
    }

    private func brand(_ data: Data, mark: Int, directory: Int, hashes: Int, flags: UInt32 = 2) -> Data {
        var result = data
        // A synthetic jbrand with the required XOR checksum; no device ID.
        result.put(UInt64(0x0102_0304_0506_0700), at: mark)
        result.put(flags.bigEndian, at: directory + 12)
        result.replaceSubrange(hashes ..< hashes + 32, with: Data(SHA256.hash(data: result.prefix(4096))))
        return result
    }

    @Test(arguments: [UInt32(0), UInt32(2)])
    func `restores only the runtime metadata`(flags: UInt32) throws {
        let fixture = try sample()
        let branded = brand(fixture.data, mark: fixture.mark, directory: fixture.directory, hashes: fixture.hashes, flags: flags)
        #expect(try removingRuntimeBrand(from: branded) == fixture.data)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try branded.write(to: file)
        #expect(try matchesToolchainDigest(file, expected: sha256(fixture.data)))
        #expect(try Data(contentsOf: file) == branded, "verification does not write the installed tool")
    }

    @Test(arguments: [UInt32(1), UInt32(3), UInt32(0x10000), UInt32.max])
    func `拒绝非预期的运行签名标志`(flags: UInt32) throws {
        let fixture = try sample()
        let changed = brand(fixture.data, mark: fixture.mark, directory: fixture.directory, hashes: fixture.hashes, flags: flags)
        #expect(throws: (any Error).self) { _ = try removingRuntimeBrand(from: changed) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try changed.write(to: file)
        #expect(try !matchesToolchainDigest(file, expected: sha256(fixture.data)))
    }

    @Test(arguments: [UInt32(0), UInt32(2)], ["code", "signature", "mark", "dependency", "entitlements", "signature index"])
    func `rejects changes outside the runtime metadata`(flags: UInt32, change: String) throws {
        let fixture = try sample()
        var changed = brand(fixture.data, mark: fixture.mark, directory: fixture.directory, hashes: fixture.hashes, flags: flags)
        switch change {
        case "code":
            changed[fixture.code] ^= 1
            let page = fixture.code / 4096
            let range = try page * 4096 ..< min((page + 1) * 4096, Int(changed.number(fixture.directory + 32, as: UInt32.self, big: true)))
            changed.replaceSubrange(fixture.hashes + page * 32 ..< fixture.hashes + (page + 1) * 32, with: Data(SHA256.hash(data: changed.subdata(in: range))))
        case "signature": changed[fixture.hashes] ^= 1
        case "mark":
            changed[fixture.mark] ^= 1
            changed.replaceSubrange(fixture.hashes ..< fixture.hashes + 32, with: Data(SHA256.hash(data: changed.prefix(4096))))
        case "entitlements":
            let key = try #require(changed.range(of: Data("platform-application".utf8)))
            changed[key.lowerBound] ^= 1
        case "signature index":
            let image = try MachOImage(changed)
            let command = try #require(image.commands.first { $0.kind == 0x1D })
            let signature = try Int(command.bytes.number(8, as: UInt32.self))
            changed.put(UInt32.max.bigEndian, at: signature + 8)
        default:
            let name = Data("/usr/lib/".utf8)
            let range = try #require(changed.range(of: name))
            changed[range.lowerBound + 1] ^= 1
            changed.replaceSubrange(fixture.hashes ..< fixture.hashes + 32, with: Data(SHA256.hash(data: changed.prefix(4096))))
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try changed.write(to: file)
        #expect(try !matchesToolchainDigest(file, expected: sha256(fixture.data)))
    }

    @Test func `malformed data stays A mismatch`() throws {
        let fixture = try sample()
        for data in [Data(), Data(fixture.data.prefix(32)), Data(fixture.data.dropLast(1))] {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            try data.write(to: file)
            #expect(try !matchesToolchainDigest(file, expected: sha256(fixture.data)))
        }
    }

    #if os(macOS)
        /// 用系统签名器模拟设备重新签署安装库的结果。
        private func resigned(_ data: Data, named name: String, in directory: URL) throws -> Data {
            let file = directory.appendingPathComponent(name)
            try data.write(to: file)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            process.arguments = ["--force", "--sign", "-", "--pagesize", "4096", "--identifier", name, file.path]
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
            return try Data(contentsOf: file)
        }

        @Test(arguments: ["Fixture.dylib", "FixtureBundle"])
        func `库重签后可还原摘要但仍拒绝篡改`(name: String) throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let resources = try #require(Bundle.module.resourceURL)
            var image = try MachOImage(Data(contentsOf: resources.appendingPathComponent("Fixtures/input/" + name)))
            let original = try image.signed(identifier: name)
            let changed = try resigned(original, named: name, in: directory)
            let file = directory.appendingPathComponent(name)
            #expect(changed != original)
            #expect(try matchesToolchainDigest(file, expected: sha256(original)))
            #expect(try Data(contentsOf: file) == changed, "校验不能改写安装库")

            let code = try MachOImage(changed).firstContent
            var broken = changed
            broken[code] ^= 1
            try broken.write(to: file)
            #expect(try !matchesToolchainDigest(file, expected: sha256(original)), "分页签名已失效")
            _ = try resigned(broken, named: name, in: directory)
            #expect(try !matchesToolchainDigest(file, expected: sha256(original)), "篡改后重签也不能匹配清单")
        }

        @Test func `可执行文件不能通过重签兼容放行`() throws {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let resources = try #require(Bundle.module.resourceURL)
            var image = try MachOImage(Data(contentsOf: resources.appendingPathComponent("Fixtures/input/FixtureCodesigned")))
            let original = try image.signed(identifier: "tool")
            _ = try resigned(original, named: "tool", in: directory)
            #expect(try !matchesToolchainDigest(directory.appendingPathComponent("tool"), expected: sha256(original)))
        }
    #endif
}
