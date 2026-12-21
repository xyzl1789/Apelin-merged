import struct ApelinCore.SkillManifest
import ApelinProtocol
import Foundation

public extension SkillCatalog {
    /// Settings ▸ Skills reads metadata for the list and asks for one body
    /// only when opening its detail page. Tests and local callers may still
    /// request a complete listing with the defaults below.
    static func listing(
        userDirectory: URL,
        includeBodies: Bool = true,
        name: String? = nil,
        query: String? = nil,
        source: AgentSkillSource? = nil,
        offset: Int = 0,
        limit: Int = 100,
    ) -> AgentSkillListResponse {
        let catalog: (skills: [SkillDocument], diagnostics: [SkillProblem])
        if includeBodies, let name {
            catalog = loadMetadata(userDirectory: userDirectory, includeDisabledUserSkills: true)
        } else {
            catalog = load(
                userDirectory: userDirectory,
                includeDisabledUserSkills: true,
                includeBodies: includeBodies,
            )
        }
        let terms = (query ?? "").split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        let matched = catalog.skills.filter { skill in
            if let name, skill.name != name { return false }
            if let source, (source == .user) != skill.isUserSkill { return false }
            let haystack = (skill.name + "\n" + skill.description).lowercased()
            return terms.allSatisfy(haystack.contains)
        }
        let safeOffset = max(0, min(offset, matched.count))
        let safeLimit = min(100, max(1, limit))
        let page = Array(matched.dropFirst(safeOffset).prefix(safeLimit))
        var problems = Array(catalog.diagnostics.prefix(20)).map {
            AgentSkillProblem(location: $0.location, message: $0.message)
        }
        var omittedProblems = max(0, catalog.diagnostics.count - problems.count)
        let returned = page.map { skill in
            let files = skill.files.keys.sorted() + (skill.directory.map(SkillReader.files(in:)) ?? [])
            let body: String
            if !includeBodies {
                body = ""
            } else if name != nil {
                if skill.isUserSkill, let loaded = readUserBody(skill, under: userDirectory) {
                    body = loaded
                } else if !skill.isUserSkill, let builtIn = BuiltInSkills.all.first(where: { $0.name == skill.name }) {
                    body = builtIn.body
                } else {
                    body = ""
                    let problem = AgentSkillProblem(location: skill.location, message: "无法读取技能 \(skill.name) 的正文。")
                    if problems.count < 20 {
                        problems.append(problem)
                    } else {
                        omittedProblems += 1
                    }
                }
            } else {
                body = skill.body
            }
            return AgentSkill(
                name: skill.name,
                description: promptDescription(skill.description, limit: 240),
                source: skill.isUserSkill ? .user : .builtIn,
                body: body,
                files: files,
                location: skill.location,
                isEnabled: skill.isEnabled,
            )
        }
        return AgentSkillListResponse(
            skills: returned,
            problems: Array(problems.prefix(20)),
            total: matched.count,
            offset: safeOffset,
            hasMore: safeOffset + returned.count < matched.count,
            omittedProblems: omittedProblems,
        )
    }

    private static func readUserBody(_ skill: SkillDocument, under userDirectory: URL) -> String? {
        guard let location = skill.location else { return nil }
        let relative = location.hasSuffix(".md") ? location : location + "/SKILL.md"
        guard let root = try? ScopedRoot(userDirectory),
              let path = try? root.resolveExisting(relative),
              let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let handle = FileHandle(forReadingAtPath: path)
        else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: SkillReader.maxFileBytes + 1),
              data.count <= SkillReader.maxFileBytes
        else { return nil }
        let body = SkillManifest(String(decoding: data, as: UTF8.self)).body
        return SkillReader.bounded(Data(body.utf8), SkillReader.maxBodyBytes)
    }
}
