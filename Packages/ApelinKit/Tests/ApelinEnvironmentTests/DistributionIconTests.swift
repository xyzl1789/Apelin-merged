import ApelinCore
import ApelinProject
import ApelinProtocol
@testable import ApelinEnvironment
import CoreGraphics
import Foundation
import ImageIO
import XCTest

final class DistributionIconTests: XCTestCase {
    private static let packageID = "com.example.tweak"
    private static let path = "images/tweak.png"
    private static let priorSHA = String(repeating: "a", count: 40)

    /// Answers the repository and Contents API without ever contacting
    /// GitHub. A push affects only the fake's blob, never a checkout.
    private final class GitHub: @unchecked Sendable {
        private let lock = NSLock()
        var branch = "release/icons"
        var branchAfterContentsRead: String?
        var blob: String?
        var type = "file"
        var truncated = false
        var writeStatus: Int?
        var reportedSHA: String?
        private(set) var reads = 0
        private(set) var writes: [[String: String]] = []

        func answer(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.host, "api.github.com")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
            if request.httpMethod == "GET" { XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData) }
            return try lock.withLock {
                func reply(_ code: Int, _ object: [String: Any]) throws -> (Data, HTTPURLResponse) {
                    let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil))
                    return (try JSONSerialization.data(withJSONObject: object), response)
                }
                if request.httpMethod == "GET", url.path.contains("/branches/") {
                    let tree = ["sha": String(repeating: "3", count: 40)]
                    return try reply(200, ["name": branch, "commit": ["commit": ["tree": tree]]])
                }
                if request.httpMethod == "GET", url.path.contains("/git/trees/") {
                    let images = String(repeating: "1", count: 40)
                    let debs = String(repeating: "2", count: 40)
                    var entries: [[String: String]] = []
                    if url.path.hasSuffix(images) {
                        if let blob { entries.append(["path": "tweak.png", "mode": "100644", "type": "blob", "sha": blob]) }
                    } else if url.path.hasSuffix(debs) {
                        for name in ["com.example.tweak_1%3a2_iphoneos-arm64.deb", "com.example.tweak_1_iphoneos-arm64e.deb", "com.example.tweakx_1_all.deb"] {
                            entries.append(["path": name, "mode": "100644", "type": "blob", "sha": DistributionIconTests.priorSHA])
                        }
                    } else {
                        entries = [["path": "images", "mode": "040000", "type": "tree", "sha": images],
                                   ["path": "debs", "mode": "040000", "type": "tree", "sha": debs]]
                    }
                    return try reply(200, ["tree": entries, "truncated": truncated])
                }
                if request.httpMethod == "DELETE" {
                    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String])
                    XCTAssertEqual(body["branch"], branch)
                    XCTAssertEqual(body["sha"], DistributionIconTests.priorSHA)
                    if url.path.contains("/debs/") {
                        XCTAssertTrue(url.absoluteString.hasSuffix("com.example.tweak_1%253a2_iphoneos-arm64.deb"))
                    } else {
                        XCTAssertEqual(url.path, "/repos/someone/packages/contents/images/tweak.png")
                    }
                    writes.append(body)
                    return try reply(200, ["content": NSNull(), "commit": ["sha": DistributionIconTests.priorSHA]])
                }
                switch (request.httpMethod ?? "", url.path) {
                case ("GET", "/repos/someone/packages"):
                    reads += 1
                    return try reply(200, [
                        "name": "packages", "full_name": "someone/packages", "owner": ["login": "someone"], "private": false,
                        "html_url": "https://github.com/someone/packages", "clone_url": "https://github.com/someone/packages.git",
                        "default_branch": branch,
                    ])
                case ("GET", "/repos/someone/packages/contents/\(DistributionIconTests.path)"):
                    reads += 1
                    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                    XCTAssertEqual(query, [URLQueryItem(name: "ref", value: branch)])
                    if let branchAfterContentsRead { branch = branchAfterContentsRead }
                    guard let blob else { return try reply(404, [:]) }
                    return try reply(200, ["type": type, "path": DistributionIconTests.path, "sha": blob])
                case ("PUT", "/repos/someone/packages/contents/\(DistributionIconTests.path)"):
                    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: String])
                    writes.append(body)
                    XCTAssertEqual(body["branch"], branch)
                    XCTAssertEqual(body["sha"], blob, "the write is conditional on the checked blob or its absence")
                    if let writeStatus { return try reply(writeStatus, [:]) }
                    let data = try XCTUnwrap(Data(base64Encoded: body["content"] ?? ""))
                    let newSHA = DistributionIcon.blobSHA(data)
                    let status = blob == nil ? 201 : 200
                    blob = newSHA
                    return try reply(status, [
                        "content": ["type": "file", "path": DistributionIconTests.path, "sha": reportedSHA ?? newSHA],
                    ])
                default:
                    XCTFail("unexpected icon request: \(request.httpMethod ?? "") \(url.path)")
                    return try reply(404, [:])
                }
            }
        }
    }

    private struct Fixture {
        let home: TemporaryHome
        let service: DistributionService
        let github: GitHub
        let project: ProjectCreateResponse
        let linked: DistributionRepository

        init(_ test: XCTestCase, signedIn: Bool = true) throws {
            home = try TemporaryHome(test)
            project = try ProjectStore(dataFolder: home.layout.data).createEmpty(name: "packages")
            let credentials = MemoryGitCredentialStore()
            if signedIn { try credentials.save(GitCredential(username: "someone", token: "fixture-token"), forHost: "github.com") }
            let git = GitService(layout: home.layout, credentials: credentials)
            let github = GitHub()
            self.github = github
            var service = DistributionService(layout: home.layout, git: git, credentials: credentials)
            service.exchange = { try github.answer($0) }
            self.service = service
            linked = DistributionRepository(
                fullName: "someone/packages", url: "https://github.com/someone/packages",
                sourceURL: "https://someone.github.io/packages/", projectID: project.projectID, projectName: project.name,
            )
            try home.layout.make(home.layout.settings)
            try JSONFile.write(linked, to: service.linkFile)
        }

        func state() async throws -> DistributionIconStatus {
            try await service.iconStatus(DistributionIconStatusRequest(packageID: DistributionIconTests.packageID))
        }

        func publish(_ expected: DistributionIconStatus, _ png: Data) async throws -> DistributionIconStatus {
            try await service.publishIcon(DistributionPublishIconRequest(
                packageID: DistributionIconTests.packageID, expected: expected, image: png, imageSHA: DistributionIcon.blobSHA(png),
            ))
        }
    }

    private func png(side: Int = 256, red: CGFloat = 1) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ))
        context.setFillColor(red: red, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func expectRefusal(_ code: ApelinError.Code, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("expected \(code)")
        } catch {
            XCTAssertEqual((error as? ApelinError)?.code, code, "\(error)")
        }
    }

    func testOnlyASingle256PixelPNGAndASafePackageNameAreAccepted() throws {
        let image = try png()
        XCTAssertNotNil(DistributionIcon.validatedPNG(image))
        XCTAssertNil(DistributionIcon.validatedPNG(try png(side: 128)))
        XCTAssertNil(DistributionIcon.validatedPNG(Data(image.prefix(32))))
        XCTAssertNil(DistributionIcon.validatedPNG(Data(image.dropLast())))
        XCTAssertNil(DistributionIcon.validatedPNG(Data(repeating: 0, count: (1 << 20) + 1)))
        XCTAssertEqual(DistributionIcon.blobSHA(Data()), "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391")
        XCTAssertEqual(DistributionIcon.filename(for: Self.packageID), "tweak.png")
        for name in ["", "com.example.", "com..example", "com.example.中文", "com.example.Tweak", "../tweak", "com.example.a/b", "com.example.a\0b"] {
            XCTAssertNil(DistributionIcon.filename(for: name), name.debugDescription)
        }
    }

    func testAddReplaceAndSkipIdenticalBytesWithoutTouchingTheClone() async throws {
        let fixture = try Fixture(self)
        let first = try png()
        let second = try png(red: 0)
        let initial = try await fixture.state()
        XCTAssertEqual(initial.repository, "someone/packages")
        XCTAssertEqual(initial.branch, "release/icons")
        XCTAssertEqual(initial.path, Self.path)
        XCTAssertNil(initial.blobSHA)
        let added = try await fixture.publish(initial, first)
        XCTAssertEqual(added.blobSHA, DistributionIcon.blobSHA(first))
        XCTAssertNil(fixture.github.writes.first?["sha"])
        XCTAssertEqual(fixture.github.writes.first?["content"], first.base64EncodedString())
        let unchanged = try await fixture.publish(added, first)
        XCTAssertEqual(unchanged, added)
        XCTAssertEqual(fixture.github.writes.count, 1)
        let replaced = try await fixture.publish(added, second)
        XCTAssertEqual(replaced.blobSHA, DistributionIcon.blobSHA(second))
        XCTAssertEqual(fixture.github.writes.last?["sha"], added.blobSHA)
        XCTAssertEqual(fixture.github.writes.last?["content"], second.base64EncodedString())
        let clone = URL(fileURLWithPath: fixture.project.path)
        for name in ["images", "debs", ".github"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: clone.appendingPathComponent(name).path))
        }
    }

    func testRefusesStaleRepositoryBranchBlobAndImageBeforeWriting() async throws {
        let fixture = try Fixture(self)
        let image = try png()
        let expected = try await fixture.state()
        fixture.github.branch = "new-default"
        await expectRefusal(.conflict) { _ = try await fixture.publish(expected, image) }
        fixture.github.branch = expected.branch
        fixture.github.blob = Self.priorSHA
        await expectRefusal(.conflict) { _ = try await fixture.publish(expected, image) }
        await expectRefusal(.conflict) {
            _ = try await fixture.service.publishIcon(DistributionPublishIconRequest(
                packageID: Self.packageID, expected: expected, image: image, imageSHA: Self.priorSHA,
            ))
        }
        await expectRefusal(.badRequest) {
            _ = try await fixture.service.publishIcon(DistributionPublishIconRequest(
                packageID: "com.other.tweak", expected: expected, image: image, imageSHA: DistributionIcon.blobSHA(image),
            ))
        }
        await expectRefusal(.badRequest) { _ = try await fixture.publish(expected, Data([137, 80])) }
        var different = fixture.linked
        different.fullName = "someone/elsewhere"
        try JSONFile.write(different, to: fixture.service.linkFile)
        await expectRefusal(.conflict) { _ = try await fixture.publish(expected, image) }
        XCTAssertTrue(fixture.github.writes.isEmpty)
    }

    func testDoesNotWriteWhenTheDefaultBranchMovesDuringTheContentsRead() async throws {
        let fixture = try Fixture(self)
        let image = try png()
        let expected = try await fixture.state()
        fixture.github.branchAfterContentsRead = "new-default"
        await expectRefusal(.conflict) { _ = try await fixture.publish(expected, image) }
        XCTAssertTrue(fixture.github.writes.isEmpty)
    }

    func testRefusesConcurrentWritesAndVerifiesTheWrittenBlob() async throws {
        let fixture = try Fixture(self)
        let image = try png()
        let expected = try await fixture.state()
        for code in [409, 422] {
            fixture.github.writeStatus = code
            await expectRefusal(.conflict) { _ = try await fixture.publish(expected, image) }
            XCTAssertNil(fixture.github.blob)
        }
        fixture.github.writeStatus = nil
        fixture.github.reportedSHA = Self.priorSHA
        await expectRefusal(.conflict) { _ = try await fixture.publish(expected, image) }
        XCTAssertEqual(fixture.github.writes.count, 3)
    }

    func testMissingProjectOrSignInAndInvalidRequestsDoNotReachGitHub() async throws {
        let unsigned = try Fixture(self, signedIn: false)
        await expectRefusal(.denied) { _ = try await unsigned.state() }
        XCTAssertEqual(unsigned.github.reads, 0)
        let fixture = try Fixture(self)
        await expectRefusal(.badRequest) {
            _ = try await fixture.service.iconStatus(DistributionIconStatusRequest(packageID: "../tweak"))
        }
        try FileManager.default.removeItem(at: URL(fileURLWithPath: fixture.project.path))
        await expectRefusal(.notFound) { _ = try await fixture.state() }
        XCTAssertEqual(fixture.github.reads, 0)
        XCTAssertTrue(fixture.github.writes.isEmpty)
    }

    func testNonFileAtIconPathIsNotAnAddOrReplacement() async throws {
        let fixture = try Fixture(self)
        fixture.github.type = "dir"
        fixture.github.blob = Self.priorSHA
        await expectRefusal(.conflict) { _ = try await fixture.state() }
        XCTAssertTrue(fixture.github.writes.isEmpty)
    }

    func testWithdrawalChecksExactFileAndSnapshot() async throws {
        let fixture = try Fixture(self)
        fixture.github.blob = Self.priorSHA
        let files = try await fixture.service.inventory(DistributionInventoryRequest(packageID: Self.packageID))
        XCTAssertEqual(files.map(\.path), [Self.path, "debs/com.example.tweak_1%3a2_iphoneos-arm64.deb", "debs/com.example.tweak_1_iphoneos-arm64e.deb"])
        let icon = try XCTUnwrap(files.first)
        fixture.github.truncated = true
        await expectRefusal(.conflict) {
            _ = try await fixture.service.withdraw(DistributionWithdrawRequest(expected: icon))
        }
        fixture.github.truncated = false
        var invalid = icon
        invalid.path = "debs/../images/tweak.png"
        await expectRefusal(.badRequest) {
            _ = try await fixture.service.withdraw(DistributionWithdrawRequest(expected: invalid))
        }
        fixture.github.blob = nil
        await expectRefusal(.conflict) {
            _ = try await fixture.service.withdraw(DistributionWithdrawRequest(expected: icon))
        }
        XCTAssertTrue(fixture.github.writes.isEmpty)
        fixture.github.blob = Self.priorSHA
        for item in files.prefix(2) {
            _ = try await fixture.service.withdraw(DistributionWithdrawRequest(expected: item))
        }
        XCTAssertEqual(fixture.github.writes.count, 2)
    }

    func testTemplateWatchesAndDeploysImages() {
        XCTAssertTrue(DistributionTemplate.workflow.contains("\"images/**\""))
        XCTAssertTrue(DistributionTemplate.updateScript.contains("cp -R images \"$site_dir/images\""))
    }
}
