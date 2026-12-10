import LurosCore
import LurosProtocol
import Foundation

/// One package the install bridge put on the device, from the moment it chose
/// the transaction ID to the removal. Written before the package is handed to
/// irisind, so a host that stops mid-install finds the transaction again;
/// `removePackage` resolves the package ID from here, never from the request.
struct InstallationRecord: Codable, Equatable, Sendable {
    enum Origin: String, Codable, Sendable {
        /// A build's artifact, recorded from the build worker.
        case build
        /// A `.deb` the user picked inside the data folder (app only).
        case file
        /// apelintest-environment's local toolchain package, `toolchain-<id>`.
        case environment
    }

    enum Status: String, Codable, Sendable {
        /// Copied to staging and checked; not handed over yet.
        case staged
        /// Handed to irisind under `transactionID`.
        case submitted
        case installed
        case failed
        /// A later install of the same bundle ID took this one's place: the
        /// app on the device is that later install's, and this record no
        /// longer answers for it or may remove it.
        case superseded
        /// Handed to irisind for removal under `removalTransactionID`.
        case removing
        case removed
    }

    /// irisind's answer once the transaction ended: what makes this record
    /// the proof of ownership.
    struct Receipt: Codable, Equatable, Sendable {
        var state: String
        var exitStatus: Int64?
        var packageID: String?
        var version: String?
        var failure: String?
        var failureText: String?
        var finishedAt: Date
        /// True when irisind did not call it a success and the package
        /// database showed the package installed all the same (#45).
        var confirmed: Bool?

        /// The install went through: irisind said so, or the database did.
        var isInstalled: Bool {
            state == "succeeded" || confirmed == true
        }
    }

    /// An app this bridge put on the device from an `.ipa`: the bundle a
    /// removal takes away again. nil for a package, which dpkg owns.
    struct Application: Codable, Equatable, Sendable {
        var bundleID: String
        var name: String
        /// `<install root>/Applications/<name>.app`, as it was copied.
        var bundlePath: String
        /// True when the app that was at this path before Luros got there was
        /// not one of its own: the record says so rather than claiming it
        /// installed the app the device had.
        var foreign: Bool?

        /// Where the bundle is now. roothide names its bootstrap folder
        /// `.jbroot-<id>`, and a jailbreak again can give that folder another
        /// name with everything inside it: the path a record was written with
        /// then names nothing while the app is on the device all the same.
        /// The recorded path is the answer while it holds this bundle;
        /// otherwise the same bundle is looked for under the root the
        /// bootstrap has today, and taken only when the `Info.plist` there is
        /// this one's — never a stranger's app that happens to share the name.
        func path(under applications: String) -> String {
            if Self.holds(bundlePath, bundleID) { return bundlePath }
            let rebased = BootstrapRootPath.rebased(bundlePath, onto: applications)
            if rebased != bundlePath, Self.holds(rebased, bundleID) { return rebased }
            let moved = applications + "/" + name + ".app"
            return Self.holds(moved, bundleID) ? moved : bundlePath
        }

        private static func holds(_ path: String, _ bundleID: String) -> Bool {
            guard let data = FileManager.default.contents(atPath: path + "/Info.plist"),
                  let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                  let identifier = plist["CFBundleIdentifier"] as? String
            else { return false }
            return identifier == bundleID
        }
    }

    var installationID: String
    var origin: Origin
    var artifactID: String
    /// Lowercase hex SHA-256 of the staged copy.
    var artifactDigest: String
    var projectID: String?
    var buildID: String?
    var packageID: String
    var version: String
    var packagingDigest: String?
    /// Lowercase UUID.
    var transactionID: String
    var taskID: String?
    var status: Status
    var createdAt: Date
    var updatedAt: Date
    /// The last irisind event the host relayed into the task.
    var followedSeq: UInt64
    var receipt: Receipt?
    var removalTransactionID: String?
    var removalTaskID: String?
    var removalReceipt: Receipt?
    /// Set once an `.ipa` is on the device; `packageID` is then its bundle ID.
    var application: Application?
}

/// `<state>/installations/<installationID>.json`, root's and 0700.
actor InstallationStore {
    private let directory: URL
    private var records: [String: InstallationRecord] = [:]
    private var loaded = false

    init(directory: URL) {
        self.directory = directory
    }

    func record(_ id: String) -> InstallationRecord? {
        loadIfNeeded()
        return records[id]
    }

    func all() -> [InstallationRecord] {
        loadIfNeeded()
        return records.values.sorted { $0.createdAt < $1.createdAt }
    }

    func save(_ record: InstallationRecord) throws {
        loadIfNeeded()
        guard Self.validID(record.installationID) else { throw LurosError(.internal, "bad installation ID") }
        var record = record
        record.updatedAt = Date()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700],
        )
        try JSONCoding.encode(record).write(
            to: directory.appendingPathComponent(record.installationID + ".json"),
            options: .atomic,
        )
        records[record.installationID] = record
    }

    @discardableResult
    func update(_ id: String, _ change: (inout InstallationRecord) -> Void) throws -> InstallationRecord {
        guard var record = record(id) else { throw LurosError(.notFound, "no installation \(id)") }
        change(&record)
        try save(record)
        return record
    }

    /// Installation IDs are lowercase UUIDs the host made.
    static func validID(_ id: String) -> Bool {
        id.count == 36 && UUID(uuidString: id) != nil && id == id.lowercased()
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let record = try? JSONCoding.decode(InstallationRecord.self, from: data),
                  record.installationID + ".json" == file.lastPathComponent else { continue }
            records[record.installationID] = record
        }
    }
}
