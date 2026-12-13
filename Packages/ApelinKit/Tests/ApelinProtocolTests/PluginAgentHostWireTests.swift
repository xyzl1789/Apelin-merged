import ApelinCore
import ApelinProtocol
import Foundation
import XCTest

extension PluginAgentHostWireTests {
    func testPetRequestIsBoundToOneClickAndOneMember() throws {
        let key = binding
        let source = AgentPluginBinding(pluginID: key.pluginID, version: key.version,
            reviewDigest: key.contentDigest, instanceID: key.instanceID, source: .jsHost)
        let action = AgentPluginPetAction(binding: source, identifier: "sys_stats", title: "系统状态")
        let request = PetPluginRequest(action: action, now: 100)
        let decoded = try JSONCoding.decode(PetPluginRequest.self, from: JSONCoding.encode(request))
        let invocation = try decoded.invocation(now: 101)
        XCTAssertEqual(invocation.kind, .petAction)
        XCTAssertEqual(invocation.member, action.identifier)
        XCTAssertEqual(invocation.binding, key)
        XCTAssertEqual(invocation.invocationID, request.id)
        XCTAssertEqual(invocation.arguments, .object([:]))
        XCTAssertEqual(invocation.meta, .object([:]))
        XCTAssertEqual(invocation.expiresUptime, 106)
        XCTAssertThrowsError(try decoded.invocation(now: 106))
        XCTAssertThrowsError(try PetPluginRequest(now: 100).invocation(now: 100))
        XCTAssertThrowsError(try PetPluginReply(request: request, actions: [action]).validate(for: request, now: 101))
        let other = PetPluginRequest(action: action, now: 100)
        XCTAssertThrowsError(try PetPluginReply(request: request).validate(for: other, now: 101))
    }

    func testPetCatalogRejectsStaleOrAmbiguousBindings() throws {
        let key = binding
        let source = AgentPluginBinding(pluginID: key.pluginID, version: key.version,
            reviewDigest: key.contentDigest, instanceID: key.instanceID, source: .jsHost)
        let action = AgentPluginPetAction(binding: source, identifier: "stats", title: "统计")
        let request = PetPluginRequest(now: 10)
        let event = AgentPluginPetBubble(binding: source, text: "数据", duration: 4, expiresUptime: 14)
        let result = PetPluginReply(request: request, actions: [action], bubble: event)
        let decoded = try JSONCoding.decode(PetPluginReply.self, from: JSONCoding.encode(result))
        try decoded.validate(for: request, now: 10.2)
        XCTAssertThrowsError(try decoded.validate(for: request, now: 10.9))
        XCTAssertThrowsError(try PetPluginReply(request: request, actions: [action, action]).validate(for: request, now: 10))
        let changed = AgentPluginBinding(pluginID: key.pluginID, version: key.version,
            reviewDigest: key.contentDigest, instanceID: UUID(), source: .jsHost)
        let stale = AgentPluginPetBubble(binding: changed, text: "旧实例", duration: 4, expiresUptime: 14)
        XCTAssertThrowsError(try PetPluginReply(request: request, actions: [action], bubble: stale).validate(for: request, now: 10))
        let expired = AgentPluginPetBubble(binding: source, text: "过期", duration: 2, expiresUptime: 10)
        XCTAssertThrowsError(try PetPluginReply(request: request, bubble: expired).validate(for: request, now: 10))
        let future = AgentPluginPetBubble(binding: source, text: "未来", duration: 2, expiresUptime: 13)
        XCTAssertThrowsError(try PetPluginReply(request: request, bubble: future).validate(for: request, now: 10))
        let overflow = (1...5).map { AgentPluginPetAction(binding: source, identifier: "stat_\($0)", title: "统计") }
        XCTAssertThrowsError(try PetPluginReply(request: request, actions: overflow).validate(for: request, now: 10))
        let missing = AgentPluginBinding(pluginID: "test.plugin", version: key.version,
            reviewDigest: key.contentDigest, instanceID: key.instanceID)
        let invalid = AgentPluginPetAction(binding: missing, identifier: "stats", title: "旧来源")
        XCTAssertThrowsError(try PetPluginRequest(action: invalid, now: 10).invocation(now: 11))
    }
}

/// 直接验证生产协议的身份、期限和结果字段；不代表插件宿主或 JS 行为已验收。
final class PluginAgentHostWireTests: XCTestCase {
    private var binding: PluginAgentHostBinding {
        .init(pluginID: "test.plugin_name", version: "1.0", contentDigest: String(repeating: "a", count: 64), instanceID: UUID())
    }

    private func call(_ binding: PluginAgentHostBinding? = nil, kind: PluginAgentHostMemberKind = .tool,
                      expires: TimeInterval = 106) -> PluginAgentHostDispatchRequest {
        .init(invocationID: UUID(), binding: binding ?? self.binding, kind: kind,
              member: kind == .hook ? "BeforePrompt" : "echo", arguments: .object(["中文": .string("完整输入")]),
              expiresUptime: expires)
    }

    func testContentIdentityDoesNotImportLegacyAuthority() throws {
        let identity = binding
        try identity.validate()
        let object = try JSONCoding.decode(JSONValue.self, from: JSONCoding.encode(identity))
        XCTAssertEqual(object["contentDigest"], .string(identity.contentDigest))
        for field in ["reviewDigest", "authorization", "nativeGranted", "ownerVerified", "approvalID", "sessionID"] {
            XCTAssertNil(object[field])
        }
        XCTAssertEqual(try JSONCoding.decode(PluginAgentHostBinding.self, from: JSONCoding.encode(identity)), identity)
    }

    func testMalformedIdentityAndForeignDigestAreRejected() {
        let original = binding
        for (plugin, version, digest) in [
            ("../outside", "1", original.contentDigest), ("test.plugin", "", original.contentDigest),
            ("test.plugin", "1", String(repeating: "A", count: 64)), ("test.plugin", "1", "a"),
        ] {
            XCTAssertThrowsError(try PluginAgentHostBinding(pluginID: plugin, version: version, contentDigest: digest, instanceID: UUID()).validate())
        }
    }

    func testOriginalDeadlineCannotBeExtendedOrNonFinite() throws {
        try call(expires: 108).validate(now: 100)
        for value in [100.0, 99, 108.001, .infinity, .nan] {
            XCTAssertThrowsError(try call(expires: value).validate(now: 100))
        }
        XCTAssertThrowsError(try call().validate(now: .nan))
    }

    func testArgumentsMustBeObjectAndWithinTheWholeEnvelopeBudget() throws {
        let original = call()
        XCTAssertThrowsError(try PluginAgentHostDispatchRequest(invocationID: original.invocationID, binding: original.binding,
            kind: .tool, member: "echo", arguments: .array([]), expiresUptime: 106).validate(now: 100))
        XCTAssertThrowsError(try PluginAgentHostDispatchRequest(invocationID: original.invocationID, binding: original.binding,
            kind: .tool, member: "echo", arguments: .object(["body": .string(String(repeating: "大", count: 64 * 1024))]),
            expiresUptime: 106).validate(now: 100))
        XCTAssertThrowsError(try PluginAgentHostDispatchRequest(invocationID: original.invocationID, binding: original.binding,
            kind: .tool, member: "echo", arguments: .object([:]), meta: .null, expiresUptime: 106).validate(now: 100))
    }

    func testReplyBelongsToExactlyOneInvocationAndInstance() throws {
        let request = call()
        let good = PluginAgentHostDispatchResponse(invocationID: request.invocationID, binding: request.binding,
            kind: .tool, tool: .init(text: "中文输出"))
        try good.validate(for: request, now: 101)
        XCTAssertThrowsError(try good.validate(for: call(request.binding), now: 101))
        XCTAssertThrowsError(try good.validate(for: request, now: 106))
        let other = PluginAgentHostBinding(pluginID: request.binding.pluginID, version: request.binding.version,
            contentDigest: request.binding.contentDigest, instanceID: UUID())
        let foreign = PluginAgentHostDispatchResponse(invocationID: request.invocationID, binding: other, kind: .tool, tool: .init(text: "旧结果"))
        XCTAssertThrowsError(try foreign.validate(for: request, now: 101))
    }

    func testReplyKindCannotMixToolHookAndPetFields() throws {
        let request = call()
        let mixed = PluginAgentHostDispatchResponse(invocationID: request.invocationID, binding: request.binding,
            kind: .tool, tool: .init(text: "输出"), hook: .init(), petText: "额外气泡")
        XCTAssertThrowsError(try mixed.validate(for: request, now: 101))
        let missing = PluginAgentHostDispatchResponse(invocationID: request.invocationID, binding: request.binding, kind: .tool)
        XCTAssertThrowsError(try missing.validate(for: request, now: 101))
    }

    func testJSAndLegacySourcesCannotShareApprovalOrResultAuthority() throws {
        let host = binding
        let modern = AgentPluginBinding(pluginID: "test.plugin", version: host.version, reviewDigest: host.contentDigest,
            instanceID: host.instanceID, source: .jsHost)
        let legacy = AgentPluginBinding(pluginID: modern.pluginID, version: modern.version,
            reviewDigest: modern.reviewDigest, instanceID: modern.instanceID)
        XCTAssertNotEqual(modern, legacy)
        let id = UUID()
        let modernCall = AgentPluginInvocation(requestID: id, sessionID: UUID().uuidString, toolCallID: "one",
            binding: modern, member: "xyzl_plugin_echo", argumentsJSON: "{}")
        let oldCall = AgentPluginInvocation(requestID: id, sessionID: modernCall.sessionID, toolCallID: modernCall.toolCallID,
            binding: legacy, member: modernCall.member, argumentsJSON: "{}")
        XCTAssertNotEqual(modernCall.approvalArguments, oldCall.approvalArguments)
        let response = PluginAgentHostDispatchResponse(invocationID: id,
            binding: .init(pluginID: modern.pluginID, version: modern.version, contentDigest: modern.reviewDigest, instanceID: modern.instanceID),
            kind: .tool, tool: .init(text: "完整结果"))
        let raw = try JSONCoding.decode(JSONValue.self, from: JSONCoding.encode(response))
        let envelope: JSONValue = .object(["pluginID": .string(modern.pluginID), "reviewDigest": .string(modern.reviewDigest),
            "text": .string("完整结果"), "isError": .bool(false), "source": .string("jsHost"),
            "contentDigest": .string(modern.reviewDigest), "upstream": raw])
        _ = try modernCall.result(AgentPluginWire.text(envelope))
        XCTAssertThrowsError(try oldCall.result(AgentPluginWire.text(envelope)))
        XCTAssertThrowsError(try modernCall.result(AgentPluginWire.text(.object(["pluginID": .string(modern.pluginID),
            "reviewDigest": .string(modern.reviewDigest), "text": .string("丢失完整结果"), "isError": .bool(false)]))))
        let savedLegacy = try JSONCoding.decode(AgentPluginBinding.self, from: JSONCoding.encode(legacy))
        XCTAssertNil(savedLegacy.source)
    }

    func testOldSyncReplyDoesNotFabricateClaimLiveness() throws {
        let response = try JSONCoding.decode(AgentPluginSyncResponse.self, from: Data(#"{"claims":[]}"#.utf8))
        XCTAssertNil(response.liveClaimIDs)
        XCTAssertTrue(response.claims.isEmpty)
    }

    func testFullUpstreamHookAndCardSurviveEncodingWithoutApplyingThem() throws {
        let request = call(kind: .hook)
        let card = PluginChatCard(pluginID: request.binding.pluginID, pluginName: "插件", title: "卡片", html: "<b>中文</b>")
        let outcome = PluginHookOutcome(blocked: false, modifiedArguments: .object(["changed": .bool(true)]),
            modifiedOutput: "上游输出", promptSections: ["第一段", "第二段"], card: card)
        let response = PluginAgentHostDispatchResponse(invocationID: request.invocationID, binding: request.binding, kind: .hook, hook: outcome)
        try response.validate(for: request, now: 101)
        let decoded = try JSONCoding.decode(PluginAgentHostDispatchResponse.self, from: JSONCoding.encode(response))
        XCTAssertEqual(decoded.hook, outcome)
        // 这是宿主传输结果，不代表 Agent 已获准改写原工具输入或真实输出。
        XCTAssertEqual(request.arguments, .object(["中文": .string("完整输入")]))
    }
}
