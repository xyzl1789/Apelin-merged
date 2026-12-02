import ApelinProtocol
import Foundation
import Testing

@Suite("技能协议兼容")
struct AgentSkillProtocolTests {
    @Test
    func `旧技能记录缺少启用状态时默认为启用`() throws {
        let old = Data(#"{"name":"legacy","description":"A skill","source":"user","body":"Instructions"}"#.utf8)
        let skill = try JSONDecoder().decode(AgentSkill.self, from: old)

        #expect(skill.name == "legacy")
        #expect(skill.files.isEmpty)
        #expect(skill.location == nil)
        #expect(skill.isEnabled)
    }

    @Test
    func `禁用状态通过协议编码往返`() throws {
        let skill = AgentSkill(
            name: "disabled",
            description: "A disabled skill",
            source: .user,
            body: "Instructions",
            location: "disabled",
            isEnabled: false,
        )
        let encoded = try JSONEncoder().encode(skill)
        let decoded = try JSONDecoder().decode(AgentSkill.self, from: encoded)
        #expect(decoded == skill)
    }
}
