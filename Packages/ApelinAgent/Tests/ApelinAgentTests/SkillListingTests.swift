@testable import ApelinAgent
import ApelinCore
import ApelinProtocol
import Foundation
import KWWKAI
import Testing

/// Settings ▸ Skills reads the catalogue a session reads: the built-ins,
/// the skills folder, and where in it each skill and problem sits.
struct SkillListingTests {
    @Test
    func `the listing names each skill's place in the folder, and each problem's`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let skills = home.dataRoot.skills
        func write(_ relative: String, _ text: String) throws {
            let url = skills.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        try write("release-notes/SKILL.md", "---\nname: release-notes\ndescription: Write release notes.\n---\nSymptom first.")
        try write("release-notes/template.md", "# Template")
        try write("nested/lint/SKILL.md", "---\nname: lint\ndescription: Lint a project.\n---\nRun the linter.")
        try write("broken/SKILL.md", "---\nname: broken\n---\nNo description.")
        try write("clash/SKILL.md", "---\nname: apelin-tweak-development\ndescription: Shadows a built-in.\n---\nNo.")

        let listing = SkillCatalog.listing(userDirectory: skills)
        let builtIn = try #require(listing.skills.first { $0.name == "apelin-project-description" })
        #expect(builtIn.source == .builtIn && builtIn.location == nil && !builtIn.files.isEmpty)
        let notes = try #require(listing.skills.first { $0.name == "release-notes" })
        #expect(notes.source == .user && notes.location == "release-notes")
        #expect(notes.body == "Symptom first." && notes.files == ["template.md"])
        #expect(listing.skills.first { $0.name == "lint" }?.location == "nested/lint")
        #expect(!listing.skills.contains { $0.name == "broken" })
        #expect(listing.problems.contains { $0.location == "broken" && $0.message.contains("description") })
        #expect(listing.problems.contains { $0.location == "clash" && $0.message.contains("built-in") })
    }

    @Test
    func `disabled user skills stay visible in Settings but are not offered or readable`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let skills = home.dataRoot.skills
        let directory = skills.appendingPathComponent("hidden", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "---\nname: hidden-skill\ndescription: A disabled skill.\n---\nPrivate instructions."
            .write(to: directory.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        try SkillActivationStore(root: skills.deletingLastPathComponent()).setEnabled(false, for: "hidden")

        let session = SkillCatalog.load(userDirectory: skills)
        #expect(!session.skills.contains { $0.name == "hidden-skill" })
        #expect(session.skills.contains { $0.name == "apelin-tweak-development" })

        let all = SkillCatalog.load(userDirectory: skills, includeDisabledUserSkills: true)
        let disabled = try #require(all.skills.first { $0.name == "hidden-skill" })
        #expect(!disabled.isEnabled)
        #expect(!SkillCatalog.promptSection(all.skills).contains("hidden-skill"))
        #expect(SkillCatalog.promptSection(all.skills).contains("apelin-tweak-development"))

        let listing = SkillCatalog.listing(userDirectory: skills)
        #expect(listing.skills.first { $0.name == "hidden-skill" }?.isEnabled == false)
        #expect(listing.skills.first { $0.name == "apelin-tweak-development" }?.isEnabled == true)
        #expect(!SkillTools(directory: skills).list().skills.contains { $0.name == "hidden-skill" })
        #expect(throws: ToolArgumentError.self) {
            try SkillReader(userDirectory: skills).read(["name": "hidden-skill"])
        }
    }

    @Test
    func `grill-me 保留内置身份并报告用户同名冲突`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let directory = home.dataRoot.skills.appendingPathComponent("grill-me", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("SKILL.md")
        let userText = "---\nname: grill-me\ndescription: 用户同名技能\n---\n不能覆盖内置技能。"
        try userText.write(to: file, atomically: true, encoding: .utf8)
        let catalog = SkillCatalog.load(userDirectory: home.dataRoot.skills)
        let matches = catalog.skills.filter { $0.name == "grill-me" }
        #expect(matches.count == 1)
        let builtIn = try #require(matches.first)
        #expect(!builtIn.isUserSkill)
        #expect(builtIn.body.contains("一次只问一个问题"))
        #expect(builtIn.body.contains("推荐不是决定"))
        #expect(builtIn.body.contains("$ARGUMENTS"))
        #expect(catalog.diagnostics.contains { $0.location == "grill-me" && $0.message.contains("built-in") })
        #expect(try String(contentsOf: file, encoding: .utf8) == userText)
    }

    @Test
    func `a location is the folder of a SKILL.md, else the file, and nothing outside`() {
        let root = "/data/skills"
        #expect(SkillCatalog.location(of: "/data/skills/a/SKILL.md", in: root) == "a")
        #expect(SkillCatalog.location(of: "/data/skills/notes.md", in: root) == "notes.md")
        #expect(SkillCatalog.location(of: "/data/skills/SKILL.md", in: root) == nil)
        #expect(SkillCatalog.location(of: "/data/other/a/SKILL.md", in: root) == nil)
    }
}
