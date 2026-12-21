import ApelinProtocol
import Foundation
import KWWKAI

/// `apelin_skill_read`: a skill's instructions, or one file from its folder,
/// read when a task calls for them.
struct SkillReader {
    static let maxBodyBytes = 64 * 1024
    static let maxFileBytes = 256 * 1024
    static let maxListedFiles = 100

    let userDirectory: URL

    func read(_ arguments: JSONValue) throws -> String {
        let asked = try arguments.requireString("name")
        let available = SkillCatalog.loadMetadata(userDirectory: userDirectory).skills
        let name = available.contains { $0.name == asked } ? asked : BuiltInSkills.legacyNames[asked] ?? asked
        guard let metadata = available.first(where: { $0.name == name }) else {
            throw ToolArgumentError("没有名为 \(name) 的技能。现有技能：\(available.map(\.name).joined(separator: "、"))。")
        }
        let detail = SkillCatalog.listing(
            userDirectory: userDirectory,
            includeBodies: true,
            name: name,
            limit: 1,
        )
        if let problem = detail.problems.first(where: { $0.location == metadata.location && $0.message.contains("无法读取技能") }) {
            throw ToolArgumentError(problem.message)
        }
        guard let skill = detail.skills.first else {
            throw ToolArgumentError("无法读取技能 \(name) 的正文。")
        }
        if let file = arguments.argNonEmptyString("file") {
            if !metadata.isUserSkill,
               let builtIn = BuiltInSkills.all.first(where: { $0.name == name }),
               let contents = builtIn.files[file] {
                return Self.bounded(Data(contents.utf8), Self.maxFileBytes)
            }
            guard metadata.isUserSkill,
                  let location = metadata.location,
                  !location.hasSuffix(".md")
            else {
                let files = skill.files
                throw ToolArgumentError(files.isEmpty
                    ? "\(name) has no files; leave file out to read its instructions."
                    : "\(name) has no file \(file). Its files: \(files.joined(separator: ", ")).")
            }
            let directory = userDirectory.appendingPathComponent(location, isDirectory: true).path
            return try readFile(file, in: directory)
        }
        var text = skill.body
        if !skill.files.isEmpty {
            text += "\n\nFiles in this skill's folder (apelin_skill_read with file): " + skill.files.joined(separator: ", ")
        }
        return text
    }

    private func readFile(_ relative: String, in directory: String) throws -> String {
        let root = try ScopedRoot(URL(fileURLWithPath: directory, isDirectory: true))
        let path = try root.resolveExisting(relative)
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let handle = FileHandle(forReadingAtPath: path)
        else {
            throw ToolArgumentError("\(relative) is not a file.")
        }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maxFileBytes + 1) ?? Data()
        guard !data.prefix(8192).contains(0) else {
            throw ToolArgumentError("\(relative) is not a text file.")
        }
        return Self.bounded(data, Self.maxFileBytes)
    }

    static func bounded(_ data: Data, _ limit: Int) -> String {
        guard data.count > limit else { return String(decoding: data, as: UTF8.self) }
        return String(decoding: data.prefix(limit), as: UTF8.self) + "\n… (truncated)"
    }

    /// Regular files below the folder, without following links, hidden
    /// entries or the `SKILL.md` already read.
    static func files(in directory: String) -> [String] {
        guard let walker = FileManager.default.enumerator(atPath: directory) else { return [] }
        var files: [String] = []
        while let relative = walker.nextObject() as? String {
            let name = (relative as NSString).lastPathComponent
            if name.hasPrefix(".") {
                if walker.fileAttributes?[.type] as? FileAttributeType == .typeDirectory {
                    walker.skipDescendants()
                }
                continue
            }
            guard walker.fileAttributes?[.type] as? FileAttributeType == .typeRegular, relative != "SKILL.md" else {
                continue
            }
            files.append(relative)
            if files.count == maxListedFiles {
                break
            }
        }
        return files.sorted()
    }
}
