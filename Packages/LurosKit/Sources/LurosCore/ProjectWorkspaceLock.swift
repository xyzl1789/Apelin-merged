import CryptoKit
import Darwin
import Foundation

/// Cross-process build coordination, shared by app editors and mobile workers.
/// It is not a filesystem sandbox: external processes can still change sources.
public enum ProjectWorkspaceLock {
    public enum Failure: LocalizedError {
        case unavailable, busy
        public var errorDescription: String? {
            switch self {
            case .unavailable: String(localized: "Project coordination is unavailable.")
            case .busy: String(localized: "The project is busy. Try again when the current operation finishes.")
            }
        }
    }

    public static func acquire(root: URL, exclusive: Bool, resource: String? = nil) throws -> Lease {
        guard let real = CanonicalPath.resolve(root.path) else { throw Failure.unavailable }
        let parent = URL(fileURLWithPath: real).deletingLastPathComponent()
        let directory = parent.appendingPathComponent(".apelintest-coordination", isDirectory: true)
        let created = mkdir(directory.path, 0o755) == 0
        if !created, errno != EEXIST { throw Failure.unavailable }
        let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryFD >= 0 else { throw Failure.unavailable }
        defer { close(directoryFD) }
        if created, geteuid() == 0 { _ = fchown(directoryFD, 501, 501) }
        guard let canonical = CanonicalPath.resolve(directory.path), canonical == directory.path else { throw Failure.unavailable }
        let stable = BootstrapRootPath.belowRoot(real) ?? real
        let key = SHA256.hash(data: Data((stable + (resource.map { "\0" + $0 } ?? "")).utf8)).map { String(format: "%02x", $0) }.joined()
        let fd = openat(directoryFD, key + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            close(fd); throw Failure.unavailable
        }
        if geteuid() == 0 { _ = fchown(fd, 501, 501) }
        guard flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            let saved = errno
            close(fd)
            if saved == EWOULDBLOCK { throw Failure.busy }
            throw Failure.unavailable
        }
        return Lease(descriptor: fd)
    }
    public static func wait(root: URL, exclusive: Bool) async throws -> Lease {
        while true {
            try Task.checkCancellation()
            do { return try acquire(root: root, exclusive: exclusive) }
            catch Failure.busy { try await Task.sleep(for: .milliseconds(50)) }
        }
    }
    public static func wait(root: URL, cancelled: () -> Bool, waiting: () -> Void = {}) throws -> Lease {
        var announced = false
        while true {
            if cancelled() { throw CancellationError() }
            do { return try acquire(root: root, exclusive: true) }
            catch Failure.busy {
                if !announced { waiting(); announced = true }
                usleep(50000)
            }
        }
    }
    /// Locate a project for app edits, including files below nested folders.
    public static func projectRoot(containing url: URL) -> URL? {
        guard !CanonicalPath.containsNUL(url.path) else { return nil }
        var current = url.deletingLastPathComponent()
        while current.path != "/" {
            if let real = CanonicalPath.resolve(current.path),
               FileManager.default.fileExists(atPath: URL(fileURLWithPath: real).appendingPathComponent("luros-project.json").path) {
                return URL(fileURLWithPath: real)
            }
            current.deleteLastPathComponent()
        }
        return nil
    }
    public final class Lease: NSObject, @unchecked Sendable {
        private let descriptor: Int32
        private let mutex = NSLock()
        @objc dynamic private var ended = false
        fileprivate init(descriptor: Int32) { self.descriptor = descriptor; super.init() }
        @objc dynamic public func finish() {
            mutex.lock(); defer { mutex.unlock() }
            guard !ended else { return }
            ended = true
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        deinit { finish() }
    }
}
