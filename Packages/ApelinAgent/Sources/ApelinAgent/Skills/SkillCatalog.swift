import struct ApelinCore.SkillActivationStore
import struct ApelinCore.SkillManifest
import enum ApelinProtocol.TokenEstimate
import Darwin
import Foundation
import KWWKAgent

/// A skill as the session uses it.
public struct SkillDocument: Sendable, Hashable {
    public var name: String
    public var description: String
    public var body: String
    /// True for skills read from the user's folder.
    public var isUserSkill: Bool
    /// Whether this user skill is offered to sessions. Built-ins are always enabled.
    public var isEnabled: Bool
    /// The folder a user skill's `SKILL.md` sits in, whose other files
    /// `apelin_skill_read` may read; nil for a built-in or a root-level `.md`.
    public var directory: String?
    /// A built-in skill's files, by name, which `apelin_skill_read` serves as a
    /// user skill's folder is served.
    public var files: [String: String]
    /// A user skill's place in the skills folder, relative to it: what
    /// removing the skill takes away (`SkillCatalog.location`).
    public var location: String?
    /// A user skill's manifest path for reading its instructions only when requested.
    public var filePath: String?

    public init(
        name: String,
        description: String,
        body: String,
        isUserSkill: Bool = false,
        isEnabled: Bool = true,
        directory: String? = nil,
        files: [String: String] = [:],
        location: String? = nil,
        filePath: String? = nil,
    ) {
        self.name = name
        self.description = description
        self.body = body
        self.isUserSkill = isUserSkill
        self.isEnabled = isEnabled
        self.directory = directory
        self.files = files
        self.location = location
        self.filePath = filePath
    }

    public var metadataOnly: SkillDocument {
        SkillDocument(
            name: name,
            description: description,
            body: "",
            isUserSkill: isUserSkill,
            isEnabled: isEnabled,
            directory: directory,
            files: [:],
            location: location,
            filePath: filePath,
        )
    }
}

/// Something in the skills folder that is not offered as it stands, or is
/// offered with a warning: kwwk's diagnostic, or a built-in's name taken.
public struct SkillProblem: Sendable, Hashable, CustomStringConvertible {
    public var path: String
    /// What removing it takes away, relative to the skills folder.
    public var location: String?
    public var message: String

    public var description: String {
        "\(path): \(message)"
    }
}

/// The built-in skills plus the user's, from
/// `~/Documents/wiki.qaq.apelin/skills` (kwwk's skill format: a folder per
/// skill with a `SKILL.md`, or a root-level `.md`, with `name` and
/// `description` frontmatter).
///
/// The system prompt lists only each skill's name and description, as pi's
/// `<available_skills>` does; the body is read on demand with `apelin_skill_read`,
/// since the file tools cannot read outside the project.
public enum SkillCatalog {
    static let maximumPromptUserSkills = 20
    static let maximumPromptUserTokens = 2500.0
    static let maximumPromptUserDescriptionLength = 160
    private static let maximumSkillWalkDepth = 32

    /// 固定版本 kwwk 仍会为长描述发出警告，但照常加载技能；只忽略这一条诊断。
    static func isIgnoredDiagnostic(_ diagnostic: SkillDiagnostic) -> Bool {
        diagnostic.code == .invalidMetadata && diagnostic.message.hasPrefix("description exceeds ")
    }

    public static func load(
        userDirectory: URL,
        includeDisabledUserSkills: Bool = false,
        includeBodies: Bool = true,
        forceRefresh: Bool = false,
    ) -> (skills: [SkillDocument], diagnostics: [SkillProblem]) {
        let loaded = SkillCatalogCache.shared.load(
            userDirectory: userDirectory,
            includeBodies: includeBodies,
            forceRefresh: forceRefresh,
        ) {
            buildCatalog(userDirectory: userDirectory, includeBodies: includeBodies)
        }
        guard !includeDisabledUserSkills else { return loaded }
        return (loaded.skills.filter { !$0.isUserSkill || $0.isEnabled }, loaded.diagnostics)
    }

    public static func loadMetadata(
        userDirectory: URL,
        includeDisabledUserSkills: Bool = false,
        forceRefresh: Bool = false,
    ) -> (skills: [SkillDocument], diagnostics: [SkillProblem]) {
        load(
            userDirectory: userDirectory,
            includeDisabledUserSkills: includeDisabledUserSkills,
            includeBodies: false,
            forceRefresh: forceRefresh,
        )
    }

    public static func invalidate(userDirectory: URL) {
        SkillCatalogCache.shared.invalidate(userDirectory: userDirectory)
    }

    private static func buildCatalog(userDirectory: URL, includeBodies: Bool) -> (skills: [SkillDocument], diagnostics: [SkillProblem]) {
        var skills = includeBodies ? BuiltInSkills.all : BuiltInSkills.all.map(\.metadataOnly)
        var names = Set(skills.map(\.name))
        let loaded = loadFolder(userDirectory, loadBodies: includeBodies)
        let userRoot = userDirectory.standardizedFileURL.path
        let activationStore = SkillActivationStore(root: userDirectory.deletingLastPathComponent())
        let disabledLocations: Set<String>?
        do {
            disabledLocations = try activationStore.disabledLocations()
        } catch {
            disabledLocations = nil
        }
        var diagnostics = loaded.diagnostics
            .filter { !Self.isIgnoredDiagnostic($0) }
            .map {
                SkillProblem(path: $0.path, location: location(of: $0.path, in: userRoot), message: $0.message)
            }
        if disabledLocations == nil {
            diagnostics.append(SkillProblem(
                path: "skill-activation.json",
                location: nil,
                message: "无法读取技能启停状态；为避免误用，用户技能暂不提供。",
            ))
        }
        for skill in loaded.skills where !skill.disableModelInvocation {
            guard names.insert(skill.name).inserted else {
                diagnostics.append(SkillProblem(
                    path: skill.path,
                    location: location(of: skill.path, in: userRoot),
                    message: "“\(skill.name)” is the name of a built-in skill. Rename this skill to use it.",
                ))
                continue
            }
            let file = URL(fileURLWithPath: skill.path).standardizedFileURL
            let folder = file.deletingLastPathComponent().path
            let location = Self.location(of: skill.path, in: userRoot)
            let enabled = location.map { place in disabledLocations.map { !$0.contains(place) } ?? false } ?? true
            skills.append(SkillDocument(
                name: skill.name,
                description: skill.description,
                body: includeBodies ? skill.body : "",
                isUserSkill: true,
                isEnabled: enabled,
                directory: file.lastPathComponent == "SKILL.md" && folder != userRoot ? folder : nil,
                location: location,
                filePath: file.path,
            ))
        }
        return (skills, diagnostics)
    }

    /// kwwk's `Skills.load` of the skills folder `root`, kept from the files
    /// that would stop it (`SkillManifest.filesStoppingKwwk`). With none, it
    /// reads the folder itself. Else it reads a copy of the folder made of
    /// links to everything else and, in place of each such file, an empty
    /// one, which kwwk reads as no frontmatter and so no description, as
    /// `SkillManifest` reads the file itself; the paths it answers are put
    /// back under `root`. The copy is a hidden folder inside `root`, which
    /// kwwk's walk passes over, named for `root` within it, so a top-level
    /// `.md` file is judged by the same folder name.
    static func loadFolder(_ root: URL, loadBodies: Bool = true) -> (skills: [Skill], diagnostics: [SkillDiagnostic]) {
        if !loadBodies { return loadFolderMetadata(root) }
        let stoppers = Set(SkillManifest.filesStoppingKwwk(in: root))
        guard !stoppers.isEmpty else { return Skills.load(directories: [root.path], useIndex: false) }
        let manager = FileManager.default
        let scratch = root.appendingPathComponent(".check-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: scratch) }
        let copy = scratch.appendingPathComponent(root.lastPathComponent, isDirectory: true)
        var folders: Set<String> = []
        for place in stoppers {
            var parts = place.split(separator: "/").dropLast()
            while !parts.isEmpty {
                folders.insert(parts.joined(separator: "/"))
                parts = parts.dropLast()
            }
        }
        do {
            try manager.createDirectory(at: copy, withIntermediateDirectories: true)
            try link(root, into: copy, relative: "", emptied: stoppers, made: folders)
        } catch {
            // With no copy to read, the folder's skills wait for the next
            // load, and each file that stops kwwk is named as it reads.
            return ([], stoppers.sorted().map {
                SkillDiagnostic(code: .invalidMetadata, message: "description is required", path: root.appendingPathComponent($0).path)
            })
        }
        let loaded = Skills.load(directories: [copy.path], useIndex: false)
        func own(_ path: String) -> String {
            path.hasPrefix(copy.path + "/") ? root.path + path.dropFirst(copy.path.count) : path
        }
        let skills = loaded.skills.map { skill in
            var skill = skill
            skill.path = own(skill.path)
            return skill
        }
        let diagnostics = loaded.diagnostics.map { diagnostic in
            var diagnostic = diagnostic
            diagnostic.path = own(diagnostic.path)
            return diagnostic
        }
        return (skills, diagnostics)
    }

    private static func loadFolderMetadata(_ root: URL) -> (skills: [Skill], diagnostics: [SkillDiagnostic]) {
        var skills: [Skill] = []
        var diagnostics: [SkillDiagnostic] = []
        var names: Set<String> = []
        var visited: Set<String> = []
        var remaining = 4096

        func add(_ url: URL) {
            guard let chunk = SkillManifest.readHeaderChunk(at: url) else {
                diagnostics.append(SkillDiagnostic(code: .invalidMetadata, message: "failed to read skill file", path: url.path))
                return
            }
            var text = chunk.text
            if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
            if !chunk.reachedEOF, text.hasPrefix("---"), !text.contains("\n---") {
                guard let full = try? String(contentsOf: url, encoding: .utf8) else {
                    diagnostics.append(SkillDiagnostic(code: .invalidMetadata, message: "failed to read skill file", path: url.path))
                    return
                }
                text = full
            }
            let manifest = SkillManifest(text)
            let parent = url.deletingLastPathComponent().lastPathComponent
            let name = manifest.name(inFolderNamed: parent)
            let description = manifest.description
            var errors: [String] = []
            if SkillManifest.nameProblem(name) != nil {
                errors.append("skill name is invalid")
            }
            if url.lastPathComponent == "SKILL.md", name != parent {
                errors.append("name does not match parent directory")
            }
            if let description {
                if description.count > SkillManifest.maximumDescriptionLength {
                    errors.append("description exceeds \(SkillManifest.maximumDescriptionLength) characters (\(description.count))")
                }
            } else {
                errors.append("description is required")
            }
            for error in errors {
                diagnostics.append(SkillDiagnostic(code: .invalidMetadata, message: error, path: url.path))
            }
            guard errors.isEmpty, let description, names.insert(name).inserted else { return }
            skills.append(Skill(
                name: name,
                description: description,
                path: url.path,
                body: "",
                disableModelInvocation: manifest.disablesModelInvocation,
            ))
        }

        func walk(_ directory: URL, depth: Int, includeRootFiles: Bool) {
            guard depth <= maximumSkillWalkDepth, remaining > 0 else { return }
            var info = stat()
            guard stat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return }
            let identifier = "\(info.st_dev):\(info.st_ino)"
            guard visited.insert(identifier).inserted else { return }
            remaining -= 1
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() else { return }
            let skillFile = directory.appendingPathComponent("SKILL.md")
            if entries.contains("SKILL.md") {
                add(skillFile)
                return
            }
            for entry in entries where !entry.hasPrefix(".") && entry != "node_modules" {
                let url = directory.appendingPathComponent(entry)
                var item = stat()
                guard stat(url.path, &item) == 0 else { continue }
                switch item.st_mode & S_IFMT {
                case S_IFDIR:
                    walk(url, depth: depth + 1, includeRootFiles: false)
                case S_IFREG where includeRootFiles && entry.hasSuffix(".md"):
                    add(url)
                default:
                    break
                }
            }
        }

        walk(root, depth: 0, includeRootFiles: true)
        return (skills, diagnostics)
    }

    /// `source`'s entries into `copy` as links, but each place in `emptied`
    /// as an empty file and each in `made` as a folder of its own, filled the
    /// same way. Another load's hidden copy at the top is left out.
    private static func link(_ source: URL, into copy: URL, relative: String, emptied: Set<String>, made: Set<String>) throws {
        let manager = FileManager.default
        for entry in try manager.contentsOfDirectory(atPath: source.path) {
            if relative.isEmpty, entry.hasPrefix(".check-") {
                continue
            }
            let place = relative + entry
            let target = copy.appendingPathComponent(entry)
            if emptied.contains(place) {
                try Data().write(to: target, options: .withoutOverwriting)
            } else if made.contains(place) {
                try manager.createDirectory(at: target, withIntermediateDirectories: false)
                try link(source.appendingPathComponent(entry), into: target, relative: place + "/", emptied: emptied, made: made)
            } else {
                try manager.createSymbolicLink(at: target, withDestinationURL: source.appendingPathComponent(entry))
            }
        }
    }

    /// A skill file's place in the skills folder `root`, as removing the
    /// skill takes it away: a `SKILL.md`'s folder, else the file itself;
    /// nil outside the folder, or for the folder itself.
    static func location(of path: String, in root: String) -> String? {
        let file = URL(fileURLWithPath: path).standardizedFileURL
        let removed = file.lastPathComponent == "SKILL.md" ? file.deletingLastPathComponent() : file
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard removed.path.hasPrefix(prefix) else { return nil }
        return String(removed.path.dropFirst(prefix.count))
    }

    static func promptDescription(_ description: String, limit: Int = maximumPromptUserDescriptionLength) -> String {
        let singleLine = description
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard singleLine.count > limit else { return singleLine }
        guard limit > 1 else { return "…" }
        return String(singleLine.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    static func promptSection(_ skills: [SkillDocument]) -> String {
        let available = skills.filter { !$0.isUserSkill || $0.isEnabled }
        guard !available.isEmpty else { return "" }
        var lines = [SystemPromptText.skills, "", "<available_skills>"]
        var includedUserSkills = 0
        var userTokens = 0.0
        var omittedUserSkills = 0
        var overflowed = false
        for skill in available {
            if !skill.isUserSkill {
                lines.append("<skill name=\"\(escape(skill.name))\">\(escape(skill.description))</skill>")
                continue
            }
            if overflowed {
                omittedUserSkills += 1
                continue
            }
            let description = promptDescription(skill.description)
            let line = "<skill name=\"\(escape(skill.name))\" source=\"user\">\(escape(description))</skill>"
            let cost = TokenEstimate.tokens(in: line) + 0.25
            guard includedUserSkills < maximumPromptUserSkills,
                  userTokens + cost <= maximumPromptUserTokens else {
                overflowed = true
                omittedUserSkills += 1
                continue
            }
            lines.append(line)
            includedUserSkills += 1
            userTokens += cost
        }
        if omittedUserSkills > 0 {
            let noun = omittedUserSkills == 1 ? "skill is" : "skills are"
            lines.append("<skills_overflow remaining=\"\(omittedUserSkills)\">\(omittedUserSkills) more user \(noun) available. Call apelin_skill_list with query to search them on demand before calling apelin_skill_read.</skills_overflow>")
        }
        lines.append("</available_skills>")
        return lines.joined(separator: "\n")
    }

    private static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
