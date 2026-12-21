import Foundation

/// Where a skill comes from: built into Apelin, or the skills folder,
/// `~/Documents/wiki.qaq.apelin/skills`.
public enum AgentSkillSource: String, Codable, Sendable {
    case builtIn
    case user
}

/// A skill every chat is offered, as Settings ▸ Skills lists it.
public struct AgentSkill: Codable, Sendable, Equatable {
    public var name: String
    public var description: String
    public var source: AgentSkillSource
    /// The instructions, cut where `apelin_skill_read` cuts them.
    public var body: String
    /// The other files `apelin_skill_read` serves for it, relative to its folder.
    public var files: [String]
    /// A user skill's place in the skills folder, relative to it: its
    /// folder, or its file for a `.md` at the top. Absent for a built-in.
    public var location: String?
    /// Disabled user skills remain in the Settings listing; built-ins are always enabled.
    public var isEnabled: Bool

    public init(
        name: String,
        description: String,
        source: AgentSkillSource,
        body: String,
        files: [String] = [],
        location: String? = nil,
        isEnabled: Bool = true,
    ) {
        self.name = name
        self.description = description
        self.source = source
        self.body = body
        self.files = files
        self.location = location
        self.isEnabled = isEnabled
    }

    private enum CodingKeys: String, CodingKey { case name, description, source, body, files, location, isEnabled }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        description = try values.decode(String.self, forKey: .description)
        source = try values.decode(AgentSkillSource.self, forKey: .source)
        body = try values.decode(String.self, forKey: .body)
        files = try values.decodeIfPresent([String].self, forKey: .files) ?? []
        location = try values.decodeIfPresent(String.self, forKey: .location)
        isEnabled = try values.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
    }
}

/// Something in the skills folder that is not offered as it stands, or is
/// offered with a warning.
public struct AgentSkillProblem: Codable, Sendable, Equatable {
    /// What removing it takes away, relative to the skills folder, as
    /// `AgentSkill.location`; absent when that cannot be told.
    public var location: String?
    public var message: String

    public init(location: String?, message: String) {
        self.location = location
        self.message = message
    }
}

/// The skills the agent's sessions are offered, read the way a session
/// reads them. The app's alone.
public struct AgentSkillListRequest: OperationRequest {
    public typealias Response = AgentSkillListResponse
    public static let operation = AppOperation.agentSkillList

    public var includeBodies: Bool
    public var name: String?
    public var query: String?
    public var source: AgentSkillSource?
    public var offset: Int
    public var limit: Int

    private enum CodingKeys: String, CodingKey { case includeBodies, name, query, source, offset, limit }

    public init(
        includeBodies: Bool = false,
        name: String? = nil,
        query: String? = nil,
        source: AgentSkillSource? = nil,
        offset: Int = 0,
        limit: Int = 100,
    ) {
        self.includeBodies = includeBodies
        self.name = name
        self.query = query
        self.source = source
        self.offset = offset
        self.limit = limit
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        includeBodies = try values.decodeIfPresent(Bool.self, forKey: .includeBodies) ?? false
        name = try values.decodeIfPresent(String.self, forKey: .name)
        query = try values.decodeIfPresent(String.self, forKey: .query)
        source = try values.decodeIfPresent(AgentSkillSource.self, forKey: .source)
        offset = try values.decodeIfPresent(Int.self, forKey: .offset) ?? 0
        limit = try values.decodeIfPresent(Int.self, forKey: .limit) ?? 100
    }
}

public struct AgentSkillListResponse: Codable, Sendable, Equatable {
    public var skills: [AgentSkill]
    public var problems: [AgentSkillProblem]
    public var total: Int
    public var offset: Int
    public var hasMore: Bool
    public var omittedProblems: Int

    public init(
        skills: [AgentSkill] = [],
        problems: [AgentSkillProblem] = [],
        total: Int? = nil,
        offset: Int = 0,
        hasMore: Bool = false,
        omittedProblems: Int = 0,
    ) {
        self.skills = skills
        self.problems = problems
        self.total = total ?? skills.count
        self.offset = offset
        self.hasMore = hasMore
        self.omittedProblems = omittedProblems
    }

    private enum CodingKeys: String, CodingKey { case skills, problems, total, offset, hasMore, omittedProblems }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        skills = try values.decodeIfPresent([AgentSkill].self, forKey: .skills) ?? []
        problems = try values.decodeIfPresent([AgentSkillProblem].self, forKey: .problems) ?? []
        total = try values.decodeIfPresent(Int.self, forKey: .total) ?? skills.count
        offset = try values.decodeIfPresent(Int.self, forKey: .offset) ?? 0
        hasMore = try values.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        omittedProblems = try values.decodeIfPresent(Int.self, forKey: .omittedProblems) ?? 0
    }
}

public extension ApelinService {
    func agentSkillList(
        includeBodies: Bool = false,
        name: String? = nil,
        query: String? = nil,
        source: AgentSkillSource? = nil,
        offset: Int = 0,
        limit: Int = 100,
    ) async throws -> AgentSkillListResponse {
        try await send(AgentSkillListRequest(
            includeBodies: includeBodies,
            name: name,
            query: query,
            source: source,
            offset: offset,
            limit: limit,
        ))
    }

    /// One turn of a model with no session: the composer's rewrite.
    func agentRewritePrompt(
        text: String,
        provider: AgentProvider?,
        model: String?,
    ) async throws -> AgentRewritePromptResponse {
        try await send(AgentRewritePromptRequest(text: text, provider: provider, model: model))
    }
}
