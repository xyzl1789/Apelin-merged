import Darwin
import Foundation

/// Enabled state for user-installed skills, shared by Settings and every agent
/// process. Built-in skills have no record and are always enabled. Each change
/// locks, rereads and atomically replaces the file; unreadable list entries are
/// preserved with `PreservedList` rather than discarded on the next toggle.
public struct SkillActivationStore: Sendable {
    private static let fileName = "skill-activation.json"
    private static let lockName = "skill-activation.lock"
    private static let maximumFileBytes = 1_048_576
    private let root: URL

    private struct DisabledLocation: Codable {
        let location: String

        init(_ location: String) throws {
            guard Self.isValid(location) else { throw SkillActivationStoreError.invalidLocation }
            self.location = location
        }

        private enum CodingKeys: String, CodingKey { case location }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let location = try values.decode(String.self, forKey: .location)
            guard Self.isValid(location) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .location,
                    in: values,
                    debugDescription: "Invalid user skill location",
                )
            }
            self.location = location
        }

        private static func isValid(_ location: String) -> Bool {
            guard !location.isEmpty, location.utf8.count <= 4096,
                  !location.hasPrefix("/"), !location.utf8.contains(0)
            else { return false }
            return location.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".."
            }
        }
    }

    public init(root: URL) {
        self.root = root
    }

    /// The exact skill-folder locations currently disabled. A missing file
    /// means all user skills are enabled.
    public func disabledLocations() throws -> Set<String> {
        try locked { directory in
            guard directory >= 0 else { return [] }
            return Set(try read(in: directory).items.map(\.location))
        }
    }

    /// Changes one user skill without replacing a snapshot read by another
    /// process. Enabling removes its disabled record; disabling adds one.
    public func setEnabled(_ enabled: Bool, for location: String) throws {
        let record = try DisabledLocation(location)
        try locked { directory in
            guard directory >= 0 else { throw SkillActivationStoreError.unsafeFile }
            var state = try read(in: directory)
            state.items.removeAll { $0.location == record.location }
            if !enabled { state.items.append(record) }
            try write(state, in: directory)
        }
    }

    /// Changes several user skills in one locked read and atomic replacement.
    /// Existing unreadable entries remain preserved by `PreservedList`.
    public func setEnabled(_ enabled: Bool, for locations: [String]) throws {
        var unique: [String] = []
        var seen: Set<String> = []
        for location in locations where seen.insert(location).inserted {
            _ = try DisabledLocation(location)
            unique.append(location)
        }
        guard !unique.isEmpty else { return }
        let changed = Set(unique)
        try locked { directory in
            guard directory >= 0 else { throw SkillActivationStoreError.unsafeFile }
            var state = try read(in: directory)
            state.items.removeAll { changed.contains($0.location) }
            if !enabled { state.items.append(contentsOf: try unique.map(DisabledLocation.init)) }
            try write(state, in: directory)
        }
    }

    private func locked<T>(_ operation: (Int32) throws -> T) throws -> T {
        let path = root.path
        var info = stat()
        if lstat(path, &info) != 0 {
            if errno == ENOENT { return try operation(-1) }
            throw posixError()
        }
        guard info.st_mode & S_IFMT == S_IFDIR,
              let canonical = CanonicalPath.resolve(path)
        else { throw SkillActivationStoreError.unsafeFile }
        let directory = open(canonical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw posixError() }
        defer { close(directory) }
        var opened = stat()
        guard fstat(directory, &opened) == 0, info.st_dev == opened.st_dev, info.st_ino == opened.st_ino else {
            throw SkillActivationStoreError.unsafeFile
        }
        let lock = openat(directory, Self.lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard lock >= 0 else { throw posixError() }
        defer { close(lock) }
        try checkRegular(lock)
        guard flock(lock, LOCK_EX) == 0 else { throw posixError() }
        defer { flock(lock, LOCK_UN) }
        return try operation(directory)
    }

    private func read(in directory: Int32) throws -> PreservedList<DisabledLocation> {
        let descriptor = openat(directory, Self.fileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if descriptor < 0 {
            if errno == ENOENT { return PreservedList() }
            throw posixError()
        }
        defer { close(descriptor) }
        try checkRegular(descriptor)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        let data = try handle.read(upToCount: Self.maximumFileBytes + 1) ?? Data()
        guard data.count <= Self.maximumFileBytes else { throw SkillActivationStoreError.full }
        return try JSONDecoder().decode(PreservedList<DisabledLocation>.self, from: data)
    }

    private func write(_ state: PreservedList<DisabledLocation>, in directory: Int32) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        guard data.count <= Self.maximumFileBytes else { throw SkillActivationStoreError.full }
        let temporary = ".skill-activation-\(UUID().uuidString).tmp"
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw posixError() }
        defer { close(descriptor); unlinkat(directory, temporary, 0) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        try handle.write(contentsOf: data)
        guard fsync(descriptor) == 0,
              renameat(directory, temporary, directory, Self.fileName) == 0,
              fsync(directory) == 0
        else { throw posixError() }
    }

    private func checkRegular(_ descriptor: Int32) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0
        else { throw SkillActivationStoreError.unsafeFile }
    }

    private func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

public enum SkillActivationStoreError: Error, Equatable, LocalizedError {
    case full
    case invalidLocation
    case unsafeFile

    public var errorDescription: String? {
        switch self {
        case .full: "技能启停状态文件过大。"
        case .invalidLocation: "技能位置无效。"
        case .unsafeFile: "无法安全读取或写入技能启停状态。"
        }
    }
}
