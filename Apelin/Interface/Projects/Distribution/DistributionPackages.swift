import ApelinCore
import ApelinProtocol
import CryptoKit
import Darwin
import Foundation

/// A release package a build left in `Builds/`, offered only while the file
/// there still has the bytes the build recorded, so what is shared or
/// published is the package that build made, never built or packaged again.
struct DistributionPackage: Sendable {
    /// How far it has gone. Published (the linked repository's clone holds
    /// these bytes under the name publishing gives them) says more than
    /// Shared (a share sheet completed with them), which says more than
    /// Built.
    enum State {
        case built, shared, published

        var title: String {
            switch self {
            case .built: String(localized: "Built")
            case .shared: String(localized: "Shared")
            case .published: String(localized: "Published")
            }
        }
    }

    var artifactID: String
    var projectID: String
    var bootstrap: BuildBootstrap
    var packageID: String
    var version: String
    var file: URL
    /// `sha256:` of the file, as its build recorded it.
    var digest: String
    var isPublished: Bool

    var state: State {
        if isPublished {
            .published
        } else if SharedPackages.contains(digest) {
            .shared
        } else {
            .built
        }
    }

    /// What sharing and publishing take.
    var item: DistributionPublishing.Item {
        DistributionPublishing.Item(path: file.path, digest: digest, packageID: packageID, version: version, bootstrap: bootstrap)
    }
}

struct DistributionAPK: Sendable {
    var artifactID: String
    var configuration: BuildConfiguration
    var packageID: String
    var version: String
    var file: URL
    var byteCount: Int64
    var digest: String
    var createdAt: Date

    var state: DistributionPackage.State {
        SharedPackages.contains(digest) ? .shared : .built
    }

    @MainActor var item: DistributionPublishing.Item {
        DistributionPublishing.Item(apk: self)
    }
}

/// The release packages the distribution page offers, read from the
/// artifact records apelin-build writes as mobile
/// (`Builds/artifacts/<artifactID>.json`: `ArtifactRecord` in ApelinBuild,
/// which the app does not link), each file read back before it is offered.
enum DistributionPackages {
    /// The fields of `ArtifactRecord` read here.
    private struct Record: Decodable {
        var artifactID: String
        var buildID: String?
        var projectID: String
        var configuration: String
        var bootstrap: String
        var path: String
        var digest: String
        var packageID: String
        var packageVersion: String
        var architecture: String
        var byteCount: Int64?
        var createdAt: Date
        /// `deb`, `ipa` or `apk`; nil in a record from before a non-deb format.
        var format: String?

        /// Whether this is an `.ipa`, which a package repository never takes.
        var isIPA: Bool { format == BuildArtifact.ipaFormat }
        /// Whether this is an `.apk`, which a package repository never takes.
        var isAPK: Bool { format == BuildArtifact.apkFormat }
    }

    private static var buildsFolder: URL {
        DataFolder.app.root.appendingPathComponent("Builds", isDirectory: true)
    }

    /// Per target, the newest release build of the project's `package` (its
    /// ID and version), or, for a workspace, whose script decides both, the
    /// newest release build's version. An older build of that version is
    /// taken instead when it is the one `repository` holds, since publishing
    /// never replaces a package under the same name. Read off the main
    /// thread.
    static func newest(
        projectID: String,
        package: (id: String, version: String)?,
        isWorkspace: Bool,
        repository: DistributionRepository?,
    ) async -> [BuildBootstrap: DistributionPackage] {
        guard isWorkspace || package != nil else { return [:] }
        return await Task.detached { () -> [BuildBootstrap: DistributionPackage] in
            let releases = records().filter { record in
                // ApelinProject's `ConfigurationName` spelling, not the wire's
                record.projectID == projectID && record.configuration == "Release"
                    // An .ipa or .apk goes nowhere a package repository takes:
                    // only a deb is published, so neither is offered here.
                    && !record.isIPA
                    && !record.isAPK
                    && (package.map { record.packageID == $0.id } ?? true)
            }
            let debs = repository.flatMap(debsFolder(of:))
            var found: [BuildBootstrap: DistributionPackage] = [:]
            for target in BuildBootstrap.allCases {
                let ofTarget = releases.filter { $0.bootstrap == target.rawValue }.sorted { $0.createdAt > $1.createdAt }
                let ofVersion = ofTarget.filter { $0.packageVersion == ofTarget.first?.packageVersion }
                let published = ofVersion.first.flatMap { newest in
                    debs.flatMap { publishedDigest(of: newest, in: $0) }
                }
                let preferred = ofVersion.filter { $0.digest == published } + ofVersion.filter { $0.digest != published }
                for record in preferred {
                    guard let file = try? verify(path: record.path, digest: record.digest) else { continue }
                    found[target] = DistributionPackage(
                        artifactID: record.artifactID,
                        projectID: record.projectID,
                        bootstrap: target,
                        packageID: record.packageID,
                        version: record.packageVersion,
                        file: file,
                        digest: record.digest,
                        isPublished: record.digest == published,
                    )
                    break
                }
            }
            return found
        }.value
    }

    /// The original build output for a transcript link, only while its record,
    /// file and recorded digest still agree. The transcript stores the artifact
    /// ID, never a copied path or a duplicate package.
    static func artifactFile(id: String) throws -> URL {
        guard !id.isEmpty,
              id.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).contains($0) }),
              let record = records().first(where: { $0.artifactID == id })
        else {
            throw ApelinError(.notFound, String(localized: "The package is no longer available. Build it again."))
        }
        return try verify(path: record.path, digest: record.digest)
    }

    static func artifactByteCount(id: String) -> Int64? {
        guard !id.isEmpty,
              id.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).contains($0) }),
              let record = records().first(where: { $0.artifactID == id })
        else { return nil }
        return record.byteCount.flatMap { $0 >= 0 ? $0 : nil }
    }

    /// An APK's path and digest, only if its project, ID and package folder agree.
    static func verifiedAPK(id: String, digest: String) throws -> URL {
        guard let record = records().first(where: { $0.artifactID == id && $0.digest == digest }) else {
            throw ApelinError(.notFound, String(localized: "The package is no longer available. Build it again."))
        }
        return try verifiedAPK(record)
    }

    private static func verifiedAPK(_ record: Record) throws -> URL {
        guard record.isAPK, UUID(uuidString: record.projectID) != nil, UUID(uuidString: record.artifactID) != nil,
              let root = CanonicalPath.resolve(buildsFolder.path),
              let path = CanonicalPath.resolve(record.path), path.hasSuffix(".apk"),
              URL(fileURLWithPath: path).deletingLastPathComponent().path == root + "/" + record.projectID + "/" + record.artifactID + "/package"
        else {
            throw ApelinError(.notFound, String(localized: "The package is no longer available. Build it again."))
        }
        return try verify(path: path, digest: record.digest)
    }

    static func newestAPKs(projectID: String) async -> [BuildConfiguration: DistributionAPK] {
        await Task.detached { () -> [BuildConfiguration: DistributionAPK] in
            let apks = records().filter { record in
                record.projectID == projectID && record.isAPK
            }
            var found: [BuildConfiguration: DistributionAPK] = [:]
            for configuration in [BuildConfiguration.release, .debug] {
                let targetName = configuration == .release ? "Release" : "Debug"
                let candidates = apks
                    .filter { $0.configuration.caseInsensitiveCompare(targetName) == .orderedSame }
                    .sorted { $0.createdAt > $1.createdAt }
                for record in candidates {
                    guard let file = try? verifiedAPK(record) else { continue }
                    let size: Int64 = record.byteCount
                        ?? ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0)
                    found[configuration] = DistributionAPK(
                        artifactID: record.artifactID,
                        configuration: configuration,
                        packageID: record.packageID,
                        version: record.packageVersion,
                        file: file,
                        byteCount: size,
                        digest: record.digest,
                        createdAt: record.createdAt,
                    )
                    break
                }
            }
            return found
        }.value
    }

    /// Workspace icons require one unambiguous package ID across verified debs.
    static func uniqueReleasePackageID(projectID: String) async -> String? {
        await Task.detached { () -> String? in
            var packageID: String?
            for record in records() where record.projectID == projectID && record.configuration == "Release" {
                if record.isIPA || record.isAPK || record.packageID == packageID { continue }
                guard (try? verify(path: record.path, digest: record.digest)) != nil else { continue }
                if packageID != nil { return nil }
                packageID = record.packageID
            }
            return packageID
        }.value
    }

    /// The build's file where the build left it, inside `Builds/`, with the
    /// bytes it recorded; throws saying which is not so.
    static func verify(path: String?, digest: String) throws -> URL {
        guard let path, let canonical = CanonicalPath.resolve(path),
              let builds = CanonicalPath.resolve(buildsFolder.path),
              CanonicalPath.isCanonical(canonical, inside: builds)
        else {
            throw ApelinError(.notFound, String(localized: "The package is no longer available. Build it again."))
        }
        guard sha256(ofFileAt: canonical) == digest else {
            throw ApelinError(.conflict, String(localized: "The package changed after it was built. Build it again before exporting."))
        }
        return URL(fileURLWithPath: canonical)
    }

    /// Deletes only the `.deb` and artifact record belonging to this verified
    /// release. Build logs, products and other artifacts remain untouched.
    static func remove(_ package: DistributionPackage) async throws {
        try await Task.detached {
            _ = try inspect(package.artifactID, intent: .release(package))
        }.value
    }

    struct LocalPackage: Sendable, Equatable {
        let artifactID: String
        let projectID: String
        let file: URL
        let version: String
        let configuration: String
        let bootstrap: String
        let createdAt: Date
        let bytes: Int64
        fileprivate let recordDigest: Data
    }

    static func localPackages() async throws -> [LocalPackage] {
        try await Task.detached(priority: .utility) { () throws -> [LocalPackage] in
            let folder = buildsFolder.appendingPathComponent("artifacts", isDirectory: true)
            guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
            guard let root = CanonicalPath.resolve(DataFolder.app.root.path),
                  CanonicalPath.resolve(folder.path) == root + "/Builds/artifacts" else { throw POSIXError(.EINVAL) }
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            return names.filter { $0.hasSuffix(".json") }.compactMap { name in
                try? inspect(String(name.dropLast(5)), intent: .list)
            }.sorted { $0.createdAt > $1.createdAt }
        }.value
    }

    static func removeLocal(_ packages: [LocalPackage]) async -> Int {
        await Task.detached(priority: .utility) {
            var failed = 0
            for package in packages {
                do { _ = try inspect(package.artifactID, intent: .storage(package)) }
                catch { failed += 1 }
            }
            return failed
        }.value
    }

    private enum Intent {
        case list, storage(LocalPackage), release(DistributionPackage)
    }

    private static func inspect(_ id: String, intent: Intent) throws -> LocalPackage {
            guard id.utf8.count == 36, UUID(uuidString: id) != nil, !id.utf8.contains(0),
                  let dataRoot = CanonicalPath.resolve(DataFolder.app.root.path),
                  let builds = CanonicalPath.resolve(buildsFolder.path),
                  builds == dataRoot + "/Builds"
            else {
                throw ApelinError(.notFound, String(localized: "The package is no longer available. Build it again."))
            }

            let dataDirectory = try openDirectory(dataRoot)
            defer { close(dataDirectory) }
            let root = try openDirectory("Builds", relativeTo: dataDirectory)
            defer { close(root) }
            let records = try openDirectory("artifacts", relativeTo: root)
            defer { close(records) }

            let recordName = id + ".json"
            let descriptor = openat(records, recordName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var metadata = stat()
            guard fstat(descriptor, &metadata) == 0,
                  metadata.st_mode & S_IFMT == S_IFREG,
                  metadata.st_size > 0,
                  metadata.st_size <= 1 << 20,
                  let data = try handle.read(upToCount: (1 << 20) + 1),
                  Int64(data.count) == metadata.st_size
            else {
                throw ApelinError(.conflict, String(localized: "The package changed after it was built. Build it again before exporting."))
            }
            let record = try JSONCoding.decode(Record.self, from: data)
            let work = builds + "/" + record.projectID + "/" + id
            let format = record.format ?? "deb"
            let recordPath = BootstrapRootPath.rebased(record.path, onto: builds)
            guard metadata.st_nlink == 1, record.artifactID == id, record.buildID == id,
                  record.projectID.utf8.count == 36, !record.projectID.utf8.contains(0), UUID(uuidString: record.projectID) != nil,
                  ["Release", "Debug"].contains(record.configuration),
                  ["deb", "ipa", "apk"].contains(format), !record.path.utf8.contains(0),
                  let canonical = CanonicalPath.resolve(recordPath),
                  let filename = canonical.split(separator: "/").last.map(String.init),
                  !filename.hasPrefix("."), filename.hasSuffix("." + format),
                  recordPath.hasSuffix("/" + record.projectID + "/" + id + (canonical == work + "/" + filename ? "/" : "/package/") + filename),
                  canonical == work + "/" + filename || canonical == work + "/package/" + filename,
                  !record.isAPK || canonical == work + "/package/" + filename
            else { throw POSIXError(.EINVAL) }

            let project = try openDirectory(record.projectID, relativeTo: root)
            defer { close(project) }
            let build = try openDirectory(id, relativeTo: project)
            defer { close(build) }
            let container = try canonical == work + "/" + filename ? build : openDirectory("package", relativeTo: build)
            defer { if container != build { close(container) } }
            var info = stat()
            guard fstatat(container, filename, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size > 0,
                  record.byteCount == nil || record.byteCount == info.st_size,
                  sha256(ofFileAt: filename, relativeTo: container) == record.digest
            else { throw POSIXError(.EINVAL) }
            let item = LocalPackage(
                artifactID: id, projectID: record.projectID, file: URL(fileURLWithPath: canonical),
                version: record.packageVersion, configuration: record.configuration, bootstrap: record.bootstrap,
                createdAt: record.createdAt, bytes: info.st_size, recordDigest: Data(SHA256.hash(data: data)),
            )
            switch intent {
            case .list: return item
            case let .storage(expected):
                guard expected == item else { throw POSIXError(.EINVAL) }
            case let .release(package):
                guard record.projectID == package.projectID, record.digest == package.digest,
                      record.packageID == package.packageID, record.packageVersion == package.version,
                      record.bootstrap == package.bootstrap.rawValue, record.configuration == "Release",
                      format == "deb", canonical == package.file.path else { throw POSIXError(.EINVAL) }
            }
            guard unchanged(metadata, in: records, name: recordName), unchanged(info, in: container, name: filename),
                  unlinkat(container, filename, 0) == 0,
                  unchanged(metadata, in: records, name: recordName), unlinkat(records, recordName, 0) == 0
            else { throw POSIXError(.EIO) }
            return item
    }

    private static func unchanged(_ before: stat, in directory: Int32, name: String) -> Bool {
        var after = stat()
        return fstatat(directory, name, &after, AT_SYMLINK_NOFOLLOW) == 0
            && after.st_dev == before.st_dev && after.st_ino == before.st_ino && after.st_nlink == 1
            && after.st_size == before.st_size && after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec
            && after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec
    }

    private static func openDirectory(_ path: String, relativeTo directory: Int32 = AT_FDCWD) throws -> Int32 {
        let descriptor = openat(directory, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return descriptor
    }

    /// `<Package>_<Version>_<Architecture>.deb`, the name
    /// `distributionPublish` gives a package in the repository's `debs/`,
    /// the epoch's colon spelled `%3a` as dpkg-name does; nil for fields it
    /// refuses, so no other path is ever made from them.
    static func fileName(package: String, version: String, architecture: String) -> String? {
        let name = "\(package)_\(version.replacingOccurrences(of: ":", with: "%3a"))_\(architecture).deb"
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.+-~_%")
        guard !package.isEmpty, !version.isEmpty, !architecture.isEmpty,
              !name.hasPrefix("."), name.count <= 255,
              name.dropLast(4).allSatisfy(allowed.contains)
        else { return nil }
        return name
    }

    /// Every record that reads, in no particular order.
    private static func records() -> [Record] {
        let folder = buildsFolder.appendingPathComponent("artifacts", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }.compactMap { name in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  var record = try? JSONCoding.decode(Record.self, from: data) else { return nil }
            // a build from before roothide renamed its root (issue #34)
            record.path = BootstrapRootPath.rebased(record.path, onto: folder.path)
            return record
        }
    }

    /// The linked repository's `debs/`, in its workspace project.
    private static func debsFolder(of repository: DistributionRepository) -> String? {
        guard let root = DataFolder.app.project(named: repository.projectName),
              let projects = CanonicalPath.resolve(DataFolder.app.projects.path),
              let clone = CanonicalPath.resolve(root.path),
              clone == projects + "/" + repository.projectName,
              let debs = CanonicalPath.resolve(clone + "/debs"),
              debs == clone + "/debs"
        else { return nil }
        return debs
    }

    /// The digest of the regular file the repository holds under the name
    /// `record`'s package is published as; nil when there is none.
    private static func publishedDigest(of record: Record, in debs: String) -> String? {
        guard let name = fileName(package: record.packageID, version: record.packageVersion, architecture: record.architecture)
        else { return nil }
        let path = debs + "/" + name
        var metadata = stat()
        guard lstat(path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        return sha256(ofFileAt: path)
    }

    private static func sha256(ofFileAt path: String, relativeTo directory: Int32) -> String? {
        let descriptor = openat(directory, path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        var hash = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 1 << 20)
            } catch {
                return nil
            }
            guard let chunk, !chunk.isEmpty else { break }
            hash.update(data: chunk)
        }
        return "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// `sha256:` and the file's hex digest, read a mebibyte at a time; nil
    /// when it cannot be read to its end.
    private static func sha256(ofFileAt path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var hash = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 1 << 20)
            } catch {
                return nil
            }
            // nil, not an empty piece, is the end of the file
            guard let chunk, !chunk.isEmpty else { break }
            hash.update(data: chunk)
        }
        return "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// The packages a share sheet completed with, by digest, newest last, in
/// the app's defaults: what makes a package Shared.
enum SharedPackages {
    private static let key = "distribution.sharedPackages"
    private static let limit = 200

    static func contains(_ digest: String) -> Bool {
        UserDefaults.standard.stringArray(forKey: key)?.contains(digest) ?? false
    }

    static func record(_ digest: String) {
        var digests = UserDefaults.standard.stringArray(forKey: key)?.filter { $0 != digest } ?? []
        digests.append(digest)
        UserDefaults.standard.set(Array(digests.suffix(limit)), forKey: key)
    }
}
