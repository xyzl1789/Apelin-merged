import ApelinCore
import ApelinProtocol
import ImageIO
import UIKit

/// One project as the sidebar's title and the picker show it.
private actor ProjectSummaryCache {
    static let shared = ProjectSummaryCache()

    private struct Flight {
        let id: UUID
        let task: Task<[ProjectSummary], Error>
    }

    private var cached: [ProjectSummary]?
    private var inFlight: Flight?
    private var generation: UInt64 = 0

    func invalidate() {
        generation &+= 1
        cached = nil
        inFlight = nil
        ProjectIcon.invalidateCaches()
    }

    func load(forceRefresh: Bool) async throws -> [ProjectSummary] {
        if !forceRefresh, let cached { return cached }
        if !forceRefresh, let inFlight { return try await inFlight.task.value }
        if forceRefresh {
            generation &+= 1
            inFlight = nil
        }

        let startGeneration = generation
        let id = UUID()
        let task = Task.detached(priority: .userInitiated) {
            try ProjectSummary.scanDisk()
        }
        inFlight = Flight(id: id, task: task)
        do {
            let projects = try await task.value
            if generation == startGeneration, inFlight?.id == id {
                cached = projects
                inFlight = nil
            }
            return projects
        } catch {
            if inFlight?.id == id { inFlight = nil }
            throw error
        }
    }
}

struct ProjectSummary: Hashable, Sendable {
    static func invalidateCache() {
        Task { await ProjectSummaryCache.shared.invalidate() }
    }

    static func invalidateCacheAndWait() async {
        await ProjectSummaryCache.shared.invalidate()
    }

    static func load(forceRefresh: Bool = false) async throws -> [ProjectSummary] {
        try await ProjectSummaryCache.shared.load(forceRefresh: forceRefresh)
    }

    fileprivate static func scanDisk() throws -> [ProjectSummary] {
        let folder = DataFolder.app
        try folder.makeLevels(to: folder.projects)
        guard let projectsPath = CanonicalPath.resolve(folder.projects.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return try FileManager.default.contentsOfDirectory(atPath: folder.projects.path).sorted().compactMap { name in
            guard let url = folder.project(named: name), let root = CanonicalPath.resolve(url.path),
                  root == projectsPath + "/" + name,
                  let manifest = CanonicalPath.resolve(root + "/apelin-project.json"),
                  manifest == root + "/apelin-project.json",
                  let data = try? Data(contentsOf: URL(fileURLWithPath: manifest)),
                  let document = try? JSONCoding.decode(JSONValue.self, from: data),
                  document["projectID"]?.stringValue != nil
            else { return nil }
            let rootURL = URL(fileURLWithPath: root, isDirectory: true)
            let isAndroid = isAndroidProject(root: rootURL, manifest: document)
            let kind: DevelopmentExtensionKind = if isAndroid {
                .app
            } else {
                switch document["kind"]?.stringValue {
                case "app": .app
                case "tweak": .tweak
                case "cli": .commandLineTool
                case "preferences": .preferenceBundle
                default: .workspace
                }
            }
            return ProjectSummary(
                name: name,
                kind: kind,
                displayName: document["displayName"]?.stringValue,
                projectID: document["projectID"]?.stringValue,
                automaticallyNamed: document["autoName"]?.boolValue == true,
                buildMethod: ProjectBuildMethod(manifest: document),
                isAndroid: isAndroid,
                created: (try? FileManager.default.attributesOfItem(atPath: root))?[.creationDate] as? Date,
            )
        }
    }

    static func isAndroidProject(root: URL, manifest: JSONValue) -> Bool {
        if manifest["kind"]?.stringValue == "android" || manifest["buildSystem"]?.stringValue == "gradle" {
            return true
        }
        let fileManager = FileManager.default
        let hasSettings = ["settings.gradle.kts", "settings.gradle"].contains { name in
            fileManager.fileExists(atPath: root.appendingPathComponent(name).path)
        }
        guard hasSettings else { return false }
        let buildFiles = ["app/build.gradle.kts", "app/build.gradle"].map {
            root.appendingPathComponent($0)
        }
        for file in buildFiles where fileManager.fileExists(atPath: file.path) {
            guard let contents = try? String(contentsOf: file, encoding: .utf8) else { continue }
            if contents.contains("com.android.application") || contents.contains("android {") {
                return true
            }
        }
        return false
    }

    let name: String
    let kind: DevelopmentExtensionKind
    var displayName: String?
    var projectID: String?
    var automaticallyNamed = false
    /// How its package is built, if it can be yet (`ProjectBuildMethod`).
    var buildMethod = ProjectBuildMethod.missingDescription
    /// True only when the manifest or standard Gradle files identify an Android app.
    /// This is a display classification; it does not claim that the build pipeline is ready.
    var isAndroid = false
    /// When its folder was made, which the project menu counts as its
    /// first use (`ProjectMenuOrder`); nil when it could not be read.
    var created: Date?

    var displayTitle: String {
        displayName.flatMap { ProjectDisplayName.isValid($0) ? $0 : nil } ?? name
    }

    var kindName: String {
        isAndroid ? String(localized: "Android App") : kind.displayName
    }
}

extension DevelopmentExtensionKind {
    /// The order kinds are listed in, workspace first.
    static let displayOrder: [DevelopmentExtensionKind] = [
        .workspace, .app, .tweak, .commandLineTool, .preferenceBundle,
    ]

    /// The kind as a section header names it.
    var displayName: String {
        switch self {
        case .workspace: String(localized: "Workspace")
        case .app: String(localized: "App")
        case .tweak: String(localized: "Tweak")
        case .commandLineTool: String(localized: "Command-Line Tool")
        case .preferenceBundle: String(localized: "Preference Bundle")
        }
    }
}

/// A project's icon: its own, when the project has one, else its kind's.
enum ProjectIcon {
    /// The project's own icon, beside its description: a square PNG. Whoever
    /// can write the project changes the icon by writing this file — the
    /// agent's file tools included — and an app sets it to the app's icon.
    static let fileName = "apelin-icon.png"

    private final class CachedEntry: NSObject {
        let mtime: TimeInterval
        let size: Int64
        let image: UIImage

        init(mtime: TimeInterval, size: Int64, image: UIImage) {
            self.mtime = mtime
            self.size = size
            self.image = image
        }
    }

    private static let rowCache: NSCache<NSString, CachedEntry> = {
        let cache = NSCache<NSString, CachedEntry>()
        cache.countLimit = 128
        return cache
    }()

    private static let menuCache: NSCache<NSString, CachedEntry> = {
        let cache = NSCache<NSString, CachedEntry>()
        cache.countLimit = 64
        return cache
    }()

    static func invalidateCaches() {
        rowCache.removeAllObjects()
        menuCache.removeAllObjects()
    }

    static func image(for project: ProjectSummary) -> UIImage? {
        if let folder = DataFolder.app.project(named: project.name) {
            let iconURL = folder.appendingPathComponent(fileName)
            if let stamp = fileStamp(at: iconURL.path) {
                let key = project.name as NSString
                if let cached = rowCache.object(forKey: key), cached.mtime == stamp.mtime, cached.size == stamp.size {
                    return cached.image
                }
                if let own = thumbnail(of: iconURL) {
                    let rendered = rounded(own)
                    rowCache.setObject(CachedEntry(mtime: stamp.mtime, size: stamp.size, image: rendered), forKey: key)
                    return rendered
                }
            }
        }
        if project.isAndroid {
            return androidImage(side: 36)
        }
        return image(for: project.kind)
    }

    private static func fileStamp(at path: String) -> (mtime: TimeInterval, size: Int64)? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        return (mtime, Int64(info.st_size))
    }

    /// A compact Android robot mark, used only for projects recognized as
    /// Gradle Android apps; it does not change the icon of ordinary iOS apps.
    static func androidImage(side: CGFloat) -> UIImage {
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        return UIGraphicsImageRenderer(bounds: bounds, format: format).image { context in
            let cg = context.cgContext
            UIBezierPath(roundedRect: bounds, cornerRadius: side * 0.23).addClip()
            UIColor.systemGreen.setFill()
            cg.fill(bounds)

            UIColor.white.setFill()
            UIColor.white.setStroke()
            let centerX = side * 0.5
            let baseY = side * 0.67
            let radius = side * 0.27
            let head = UIBezierPath(
                arcCenter: CGPoint(x: centerX, y: baseY),
                radius: radius,
                startAngle: .pi,
                endAngle: 0,
                clockwise: true,
            )
            head.close()
            head.fill()

            let antennae = UIBezierPath()
            antennae.lineWidth = max(1.5, side * 0.055)
            antennae.lineCapStyle = .round
            antennae.move(to: CGPoint(x: centerX - radius * 0.45, y: baseY - radius * 0.82))
            antennae.addLine(to: CGPoint(x: centerX - radius * 0.78, y: baseY - radius * 1.28))
            antennae.move(to: CGPoint(x: centerX + radius * 0.45, y: baseY - radius * 0.82))
            antennae.addLine(to: CGPoint(x: centerX + radius * 0.78, y: baseY - radius * 1.28))
            antennae.stroke()

            UIColor.systemGreen.withAlphaComponent(0.85).setFill()
            let eyeRadius = max(1.1, side * 0.042)
            let eyeY = baseY - radius * 0.42
            let eyeOffset = radius * 0.40
            for eyeX in [centerX - eyeOffset, centerX + eyeOffset] {
                UIBezierPath(ovalIn: CGRect(
                    x: eyeX - eyeRadius,
                    y: eyeY - eyeRadius,
                    width: eyeRadius * 2,
                    height: eyeRadius * 2,
                )).fill()
            }
        }.withRenderingMode(.alwaysOriginal)
    }

    /// Decoded at the most it is drawn, the picker's 36 pt at 3x, never
    /// whole: whoever writes the project writes this file, and a small PNG
    /// can hold an image too large to decode.
    private static func thumbnail(of url: URL) -> UIImage? {
        let scale: CGFloat = 3
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 36 * scale,
              ] as CFDictionary)
        else { return nil }
        return UIImage(cgImage: image, scale: scale, orientation: .up)
    }

    /// The kind's own icon, for a project or a template of that kind.
    static func image(for kind: DevelopmentExtensionKind) -> UIImage? {
        UIImage(named: assetName(for: kind))
    }

    /// The development extension's own icon, Apelin's braces around its
    /// mark, drawn by Scripts/render-package-icons.py.
    private static func assetName(for kind: DevelopmentExtensionKind) -> String {
        switch kind {
        case .workspace: "ProjectIconTool"
        case .app: "ProjectIconApp"
        case .tweak: "ProjectIconTweak"
        case .commandLineTool: "ProjectIconTool"
        case .preferenceBundle: "ProjectIconPreferences"
        }
    }

    /// Only the built-in artwork needs optical compensation for its inset
    /// mark and pale plate. User artwork keeps the standard toolbar size.
    static func menuImage(for project: ProjectSummary) -> UIImage? {
        let key = "\(project.name):\(project.kind.rawValue):\(project.isAndroid)" as NSString
        if let folder = DataFolder.app.project(named: project.name) {
            let iconURL = folder.appendingPathComponent(fileName)
            if let stamp = fileStamp(at: iconURL.path) {
                if let cached = menuCache.object(forKey: key), cached.mtime == stamp.mtime, cached.size == stamp.size {
                    return cached.image
                }
                if let own = thumbnail(of: iconURL) {
                    let rendered = renderMenuImage(rounded(own), side: 24)
                    menuCache.setObject(CachedEntry(mtime: stamp.mtime, size: stamp.size, image: rendered), forKey: key)
                    return rendered
                }
            }
        }
        let kindKey = "kind:\(project.kind.rawValue):\(project.isAndroid)" as NSString
        if let cached = menuCache.object(forKey: kindKey) {
            return cached.image
        }
        let fallback: UIImage?
        let side: CGFloat
        if project.isAndroid {
            fallback = androidImage(side: 24)
            side = 24
        } else {
            fallback = image(for: project.kind)
            side = 28
        }
        guard let fallback else { return nil }
        let rendered = renderMenuImage(fallback, side: side)
        menuCache.setObject(CachedEntry(mtime: 0, size: 0, image: rendered), forKey: kindKey)
        return rendered
    }

    private static func renderMenuImage(_ image: UIImage, side: CGFloat) -> UIImage {
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        return UIGraphicsImageRenderer(bounds: bounds).image { _ in image.draw(in: bounds) }.withRenderingMode(.alwaysOriginal)
    }

    /// A project's own image is square; it is shown with an app icon's
    /// corners, as the built-in ones are drawn.
    private static func rounded(_ image: UIImage) -> UIImage {
        let side = min(image.size.width, image.size.height)
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
            UIBezierPath(roundedRect: bounds, cornerRadius: side * 0.2237).addClip()
            image.draw(in: bounds)
        }
    }
}
