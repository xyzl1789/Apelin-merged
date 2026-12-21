import struct ApelinCore.SkillFolder
import struct ApelinCore.SkillManifest
import Foundation
import KWWKAgent
import KWWKAI

/// apelin_skill_list, apelin_skill_save and apelin_skill_remove: the user's
/// skills folder, written as mobile through the writer Settings ▸ Skills
/// uses (`SkillFolder`). A save is checked as kwwk will read it before it is
/// asked about, and again, staged, before it goes in.
struct SkillTools {
    /// 名称长度沿用 kwwk，描述和正文只保留格式及文件大小约束。
    static let maximumNameLength = SkillManifest.maximumNameLength
    static let maximumDescriptionLength = SkillManifest.maximumDescriptionLength
    static let maxBodyBytes = 64 * 1024
    static let defaultListLimit = 30
    static let maximumListLimit = 100
    static let maximumListDescriptionLength = 240
    static let maximumListProblems = 20

    let directory: URL

    struct Listing: Encodable {
        struct Skill: Encodable {
            var name: String
            var description: String
            /// `builtIn` or `user`.
            var source: String
            /// A user skill's place in the skills folder.
            var location: String?
            var files: [String]
        }

        struct Problem: Encodable {
            var location: String?
            var message: String
        }

        var skills: [Skill]
        var problems: [Problem]
        var total: Int
        var offset: Int
        var hasMore: Bool
        var omittedProblems: Int
    }

    struct Saved: Encodable {
        var name: String
        var location: String
        var replaced: Bool
        var note = "Every conversation lists it from its next message; apelin_skill_read reads it."
    }

    struct Removed: Encodable {
        var name: String
        var location: String
    }

    /// What a session is offered, without instructions. Results are searchable and paged.
    func list() -> Listing {
        makeListing(query: nil, source: "all", offset: 0, limit: Self.defaultListLimit)
    }

    func list(_ arguments: JSONValue) throws -> Listing {
        let source = arguments.argNonEmptyString("source")?.lowercased() ?? "all"
        guard ["all", "user", "built_in", "builtin"].contains(source) else {
            throw ToolArgumentError("source 只能是 all、user 或 built_in。")
        }
        return makeListing(
            query: arguments.argNonEmptyString("query"),
            source: source,
            offset: max(0, arguments.argInt("offset") ?? 0),
            limit: min(Self.maximumListLimit, max(1, arguments.argInt("limit") ?? Self.defaultListLimit)),
        )
    }

    private func makeListing(query: String?, source: String, offset: Int, limit: Int) -> Listing {
        let catalog = SkillCatalog.loadMetadata(userDirectory: directory)
        let terms = (query ?? "").split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        let matched = catalog.skills.filter { skill in
            guard source == "all"
                || (source == "user" && skill.isUserSkill)
                || ((source == "built_in" || source == "builtin") && !skill.isUserSkill)
            else { return false }
            let haystack = (skill.name + "\n" + skill.description).lowercased()
            return terms.allSatisfy(haystack.contains)
        }
        let page = Array(matched.dropFirst(min(offset, matched.count)).prefix(limit))
        let problems = Array(catalog.diagnostics.prefix(Self.maximumListProblems))
        return Listing(
            skills: page.map { skill in
                let files = skill.directory.map(SkillReader.files(in:)) ?? []
                return Listing.Skill(
                    name: skill.name,
                    description: SkillCatalog.promptDescription(skill.description, limit: Self.maximumListDescriptionLength),
                    source: skill.isUserSkill ? "user" : "builtIn",
                    location: skill.location,
                    files: files,
                )
            },
            problems: problems.map { Listing.Problem(location: $0.location, message: $0.message) },
            total: matched.count,
            offset: min(offset, matched.count),
            hasMore: offset + page.count < matched.count,
            omittedProblems: max(0, catalog.diagnostics.count - problems.count),
        )
    }

    /// What a save would write, checked before the user is asked.
    func change(saving arguments: JSONValue) throws -> SkillChangeApproval {
        let name = try arguments.requireString("name").trimmingCharacters(in: .whitespaces)
        if let problem = Self.nameProblem(name) {
            throw ToolArgumentError("技能名称\(problem)。")
        }
        guard !BuiltInSkills.all.contains(where: { $0.name == name }) else {
            throw ToolArgumentError("\(name) is a built-in skill's name; choose another.")
        }
        let description = try arguments.requireString("description").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !description.isEmpty, !description.contains(where: \.isNewline), !description.contains("\0"),
              description.count <= Self.maximumDescriptionLength else {
            throw ToolArgumentError("描述应为 1 到 \(Self.maximumDescriptionLength) 个字符的单行文本，说明何时使用该技能。")
        }
        let instructions = try arguments.requireString("instructions").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instructions.isEmpty, !instructions.contains("\0"), instructions.utf8.count <= Self.maxBodyBytes else {
            throw ToolArgumentError("指令必须是 1 到 \(Self.maxBodyBytes) 字节的文本。")
        }
        let text = "---\nname: \(name)\ndescription: \(description)\n---\n\n\(instructions)\n"
        guard text.utf8.count <= SkillFolder.maximumBytes else {
            throw ToolArgumentError("技能文件不能超过 \(SkillFolder.maximumBytes) 字节。")
        }
        let place = directory.appendingPathComponent(name, isDirectory: true)
        let occupied = Self.exists(place)
        if Self.exists(directory.appendingPathComponent(name + ".md")) {
            throw ToolArgumentError("\(name).md at the top of the skills folder is a skill of that name; remove it with apelin_skill_remove first, or choose another name.")
        }
        if occupied, arguments.argBool("replace") != true {
            throw ToolArgumentError("技能文件夹中已有 \(name)；传入 replace: true 以替换，或换一个名字。")
        }
        return SkillChangeApproval(
            action: "save",
            name: name,
            location: name,
            replacing: occupied,
            text: text,
        )
    }

    /// The user's skill a removal takes away, found as a session finds it.
    func change(removing arguments: JSONValue) throws -> SkillChangeApproval {
        let name = try arguments.requireString("name").trimmingCharacters(in: .whitespaces)
        let skills = SkillCatalog.load(userDirectory: directory, includeDisabledUserSkills: true).skills
        guard let skill = skills.first(where: { $0.name == name }) else {
            throw ToolArgumentError("没有名为 \(name) 的技能；apelin_skill_list 可列出全部技能。")
        }
        guard skill.isUserSkill, let location = skill.location else {
            throw ToolArgumentError("\(name) is built into Apelin and cannot be removed.")
        }
        return SkillChangeApproval(action: "remove", name: name, location: location, replacing: false, text: nil)
    }

    /// Writes the approved skill. Staged, it must read back as kwwk reads
    /// it — this name and description, no diagnostic — or nothing changes.
    func save(_ change: SkillChangeApproval) throws -> Saved {
        guard change.action == "save", let text = change.text else { throw ToolDeniedError(message: "不是要保存的技能") }
        do {
            try SkillFolder(root: directory).write(text, named: change.location, replacing: change.replacing) { staged in
                let loaded = Skills.load(directories: [staged.deletingLastPathComponent().path], useIndex: false)
                if let diagnostic = loaded.diagnostics.first(where: { !SkillCatalog.isIgnoredDiagnostic($0) }) {
                    throw ToolArgumentError("该技能不会被提供：\(diagnostic.message)。")
                }
                guard loaded.skills.contains(where: { $0.name == change.name }) else {
                    throw ToolArgumentError("该技能无法以 \(change.name) 提供。")
                }
            }
        } catch SkillFolder.Failure.exists {
            throw ToolArgumentError("技能文件夹中已有 \(change.name)；传入 replace: true 以替换。")
        }
        SkillCatalog.invalidate(userDirectory: directory)
        return Saved(name: change.name, location: change.location, replaced: change.replacing)
    }

    func remove(_ change: SkillChangeApproval) throws -> Removed {
        guard change.action == "remove" else { throw ToolDeniedError(message: "不是要移除的技能") }
        try SkillFolder(root: directory).remove(change.location)
        SkillCatalog.invalidate(userDirectory: directory)
        return Removed(name: change.name, location: change.location)
    }

    /// Why `name` is no skill name kwwk takes, or nil.
    static func nameProblem(_ name: String) -> String? {
        switch SkillManifest.nameProblem(name) {
        case .length?: "is 1 to \(maximumNameLength) characters"
        case .characters?: "takes lowercase letters, digits and hyphens only"
        case .hyphens?: "neither starts nor ends with a hyphen, nor has two in a row"
        case nil: nil
        }
    }

    private static func exists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }
}
