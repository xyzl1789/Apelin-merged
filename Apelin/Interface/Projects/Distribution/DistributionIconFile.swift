import ApelinCore
import ApelinProtocol
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The optional source icon for one package, not the project's sidebar
/// icon or the `Icon` URL carried by its package.
struct DistributionIconFile: Sendable {
    let packageID: String
    let filename: String
    let png: Data

    var localPath: String { "Distribution/" + filename }
    var repositoryPath: String { "images/" + filename }

    private static let directoryName = "Distribution"
    private static let maximumImportBytes = 32 << 20
    private static let maximumImportPixels = 64_000_000

    static func read(projectName: String, packageID: String) -> Self? {
        guard let filename = DistributionIcon.filename(for: packageID) else { return nil }
        return try? withDirectory(in: projectName) { directory, path in
            let png = try readFile(filename, in: directory, directoryPath: path)
            guard DistributionIcon.validatedPNG(png) != nil else { throw FileError.invalidImage }
            return Self(packageID: packageID, filename: filename, png: png)
        }
    }

    /// An image from Files, not its extension or thumbnail. Decode frame
    /// zero with its orientation, then fit it into a transparent square.
    static func importImage(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
            result = Result {
                guard let path = CanonicalPath.resolve(readable.path) else { throw FileError.invalidImage }
                let input = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                return try boundedRead(input, maximum: maximumImportBytes)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let data = try result?.get() else { throw FileError.invalidImage }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0,
              width <= maximumImportPixels / height,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: DistributionIcon.side,
              ] as CFDictionary),
              image.width > 0, image.height > 0,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let context = CGContext(
                  data: nil, width: DistributionIcon.side, height: DistributionIcon.side,
                  bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
              )
        else { throw FileError.invalidImage }
        let side = CGFloat(DistributionIcon.side)
        let scale = side / CGFloat(max(image.width, image.height))
        let renderedWidth = CGFloat(image.width) * scale
        let renderedHeight = CGFloat(image.height) * scale
        context.clear(CGRect(x: 0, y: 0, width: side, height: side))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(
            x: (side - renderedWidth) / 2, y: (side - renderedHeight) / 2,
            width: renderedWidth, height: renderedHeight,
        ))
        let out = NSMutableData()
        guard let square = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)
        else { throw FileError.invalidImage }
        CGImageDestinationAddImage(destination, square, nil)
        guard CGImageDestinationFinalize(destination) else { throw FileError.invalidImage }
        let png = out as Data
        guard DistributionIcon.validatedPNG(png) != nil else { throw FileError.invalidImage }
        return png
    }

    /// Replaces only the regular file the reader previewed. The temporary
    /// file is made and renamed beside it, through an open directory, not
    /// through a new lookup of an untrusted path.
    func replace(with png: Data, in projectName: String) throws -> Self {
        guard DistributionIcon.filename(for: packageID) == filename,
              DistributionIcon.validatedPNG(png) != nil
        else { throw FileError.invalidImage }
        try Self.withDirectory(in: projectName, create: self.png.isEmpty) { directory, path in
            let temporary = ".apelin-icon-" + UUID().uuidString
            let output = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard output >= 0 else { throw Self.posixError() }
            defer { close(output); unlinkat(directory, temporary, 0) }
            let handle = FileHandle(fileDescriptor: output, closeOnDealloc: false)
            try handle.write(contentsOf: png)
            guard fsync(output) == 0 else { throw Self.posixError() }
            if self.png.isEmpty {
                // 首次导入只创建新文件，绝不覆盖已有、损坏或链接的目标。
                guard Self.isAt(directory, path), linkat(directory, temporary, directory, filename, 0) == 0 else {
                    throw FileError.changed
                }
                return
            }
            let current = try? Self.readFile(filename, in: directory, directoryPath: path)
            var metadata = stat()
            guard current == self.png, Self.isAt(directory, path),
                  fstatat(directory, filename, &metadata, AT_SYMLINK_NOFOLLOW) == 0,
                  metadata.st_mode & S_IFMT == S_IFREG
            else { throw FileError.changed }
            guard fchmod(output, metadata.st_mode & 0o777) == 0,
                  renameat(directory, temporary, directory, filename) == 0
            else { throw Self.posixError() }
        }
        return Self(packageID: packageID, filename: filename, png: png)
    }

    private static func withDirectory<T>(in projectName: String, create: Bool = false, _ body: (Int32, String) throws -> T) throws -> T {
        guard let root = DataFolder.app.project(named: projectName),
              let projects = CanonicalPath.resolve(DataFolder.app.projects.path),
              CanonicalPath.resolve(root.path) == projects + "/" + projectName
        else { throw FileError.changed }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parent = open(projects, flags)
        guard parent >= 0 else { throw FileError.changed }
        defer { close(parent) }
        let project = openat(parent, projectName, flags)
        guard project >= 0 else { throw FileError.changed }
        defer { close(project) }
        if create, mkdirat(project, directoryName, 0o755) != 0, errno != EEXIST { throw posixError() }
        let directory = openat(project, directoryName, flags)
        guard directory >= 0 else { throw FileError.changed }
        defer { close(directory) }
        let path = projects + "/" + projectName + "/" + directoryName
        guard isAt(directory, path) else { throw FileError.changed }
        return try body(directory, path)
    }

    private static func readFile(_ filename: String, in directory: Int32, directoryPath: String) throws -> Data {
        let file = openat(directory, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        return try boundedRead(file, maximum: DistributionIcon.maximumBytes, at: directoryPath + "/" + filename)
    }

    private static func isAt(_ descriptor: Int32, _ path: String) -> Bool {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return fcntl(descriptor, F_GETPATH, &buffer) == 0 && String(cString: buffer) == path
    }

    private static func boundedRead(_ descriptor: Int32, maximum: Int, at path: String? = nil) throws -> Data {
        guard descriptor >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size > 0, metadata.st_size <= maximum,
              path.map({ isAt(descriptor, $0) }) ?? true,
              let data = try handle.read(upToCount: maximum + 1),
              data.count == metadata.st_size
        else { throw FileError.invalidImage }
        return data
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    enum FileError: LocalizedError {
        case changed, invalidImage

        var errorDescription: String? {
            switch self {
            case .changed: String(localized: "This file changed since it was opened.")
            case .invalidImage: String(localized: "The image could not be read.")
            }
        }
    }
}
