import ApelinCore
import Darwin
import Foundation

/// 各进程按同一规则解析短地址，不持久化随重启变化的引导根。
public enum ApelinControlDirectory {
    // Luros 和旧版本可能仍在使用 .l.<uid>，不得复用、迁移或清理。短名为最长的引导根预留空间。
    public static let token = ".apln"
    public static let pluginHostSocketName = "plugin-host.sock"
    public static let pluginHostLockName = "plugin-host.lock"
    public static let petHUDSocketName = "pet-hud.sock"
    public static let petHUDLockName = "pet-hud.lock"

    public static func normalizedHome(_ home: String) -> String {
        var path = home
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path.hasPrefix("/private/var/") ? String(path.dropFirst(8)) : path
    }

    public static func processMobileHome() -> String {
        for path in [Bundle.main.bundlePath, Bundle.main.executablePath ?? ""] {
            if BootstrapRootPath.containing(path) != nil {
                return normalizedHome(BootstrapRootPath.mobileHome(for: path))
            }
        }
        return "/var/mobile"
    }

    public static func path(home: String? = nil, uid: UInt32 = WorkerRole.mobileUID) -> String {
        "\(normalizedHome(home ?? processMobileHome()))/\(token).\(uid)"
    }

    // 先校验父目录，再只创建最后一级。已有目录不改权限、不接管所有权。
    private static func prepare(_ dir: String, uid: UInt32, temporary: Bool) -> Bool {
        let root = (dir as NSString).deletingLastPathComponent
        guard dir.hasPrefix("/"), !dir.utf8.contains(0), !root.isEmpty, root != "/",
              CanonicalPath.resolve(root) != nil, geteuid() == uid || (temporary && geteuid() == 0) else { return false }
        let created = mkdir(dir, 0o700) == 0
        guard created || errno == EEXIST else { return false }
        let fd = open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
        if created && geteuid() == 0 && uid != 0 {
            guard info.st_uid == 0, fchown(fd, uid, WorkerRole.mobileGID) == 0, fstat(fd, &info) == 0 else { return false }
        }
        return info.st_uid == uid && (temporary || info.st_mode & 0o7777 == 0o700)
    }

    public static func ensureDirectory(home: String? = nil, uid: UInt32 = WorkerRole.mobileUID) -> Bool {
        let dir = path(home: home, uid: uid)
        guard (dir + "/" + pluginHostSocketName).utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { return false }
        return prepare(dir, uid: uid, temporary: false)
    }

    public static func ensureTemporaryDirectory(home: String, uid: UInt32 = WorkerRole.mobileUID) -> String? {
        let dir = normalizedHome(home) + "/tmp"
        return prepare(dir, uid: uid, temporary: true) ? dir + "/" : nil
    }

    public static func removeLegacyDirectories() {
        let uid = WorkerRole.mobileUID
        _ = removeLegacy(at: "/tmp/com.xyzl.apelin.plugins.\(uid)", uid: uid, pet: false)
        _ = removeLegacy(at: "/private/var/tmp/com.xyzl.apelin.pet-hud", uid: uid, pet: true)
    }

    // 未知条目、链接、跨用户或仍在监听的实例都保持原样。锁最后删除。
    static func removeLegacy(at path: String, uid: UInt32, pet: Bool) -> Bool {
        guard !path.utf8.contains(0), path.hasPrefix("/"), geteuid() == uid || geteuid() == 0,
              CanonicalPath.resolve(path) != nil else { return false }
        let dir = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard dir >= 0 else { return false }
        defer { close(dir) }
        var held = stat()
        guard fstat(dir, &held) == 0, held.st_uid == uid, held.st_mode & 0o077 == 0 else { return false }
        let lock = pet ? "singleton.lock" : pluginHostLockName
        let socket = pet ? "control.sock" : pluginHostSocketName
        let descriptor = dup(dir)
        guard descriptor >= 0 else { return false }
        guard let stream = fdopendir(descriptor) else { close(descriptor); return false }
        defer { closedir(stream) }
        var names = Set<String>()
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { return false }
                break
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            guard name == lock || name == socket else { return false }
            names.insert(name)
        }
        func stillNamed() -> Bool {
            var named = stat()
            return lstat(path, &named) == 0 && named.st_dev == held.st_dev && named.st_ino == held.st_ino
        }
        if names.isEmpty { return stillNamed() && rmdir(path) == 0 }
        guard names.contains(lock) else { return false }
        let fd = openat(dir, lock, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat(), named = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == uid, info.st_nlink == 1,
              flock(fd, LOCK_EX | LOCK_NB) == 0, stillNamed(),
              fstatat(dir, lock, &named, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_dev == named.st_dev, info.st_ino == named.st_ino else { return false }
        if names.contains(socket) {
            guard fstatat(dir, socket, &named, AT_SYMLINK_NOFOLLOW) == 0, named.st_uid == uid,
                  named.st_mode & S_IFMT == S_IFSOCK, unlinkat(dir, socket, 0) == 0 else { return false }
        }
        return unlinkat(dir, lock, 0) == 0 && stillNamed() && rmdir(path) == 0
    }
}
