import ApelinCore
import ApelinProtocol
import Foundation
import XCTest

final class AgentPluginWireTests: XCTestCase {
    private var binding: AgentPluginBinding { .init(pluginID: "test.plugin", version: "1.0", reviewDigest: String(repeating: "a", count: 64), instanceID: UUID()) }
    private let session = "80754fc5-3457-4490-ab86-f9f630872ef9"
    private func invocation(_ binding: AgentPluginBinding, arguments: String = "{}", hook: AgentPluginHook? = nil) -> AgentPluginInvocation {
        .init(sessionID: session, toolCallID: "call-one", binding: binding, member: hook?.rawValue ?? "xyzl_plugin_0123456789abcdef_echo", hook: hook, argumentsJSON: arguments)
    }
    func testBindingRoundTripsWithoutApprovalOrAuthority() throws {
        let call = invocation(binding, arguments: #"{"原参数":true}"#)
        try call.validate()
        XCTAssertEqual(try JSONCoding.decode(AgentPluginInvocation.self, from: JSONCoding.encode(call)), call)
        for key in ["requestID", "sessionID", "toolCallID", "pluginID", "version", "reviewDigest", "instanceID", "member", "kind", "argumentsJSON"] {
            XCTAssertNotNil(call.approvalArguments[key])
        }
        for key in ["approvalID", "ownerVerified", "root", "evidence", "backend"] { XCTAssertNil(call.approvalArguments[key]) }
    }
    func testFullArgumentsAndEveryInstanceVersionAreDistinctApprovals() throws {
        let origin = binding, call = invocation(origin, arguments: #"{"x":1}"#)
        let changed = invocation(origin, arguments: #"{"x":2}"#)
        XCTAssertNotEqual(call.approvalArguments, changed.approvalArguments)
        let version = AgentPluginBinding(pluginID: origin.pluginID, version: "2.0", reviewDigest: origin.reviewDigest, instanceID: origin.instanceID)
        let ticket = AgentPluginBinding(pluginID: origin.pluginID, version: origin.version, reviewDigest: origin.reviewDigest, instanceID: UUID())
        let digest = AgentPluginBinding(pluginID: origin.pluginID, version: origin.version, reviewDigest: String(repeating: "b", count: 64), instanceID: origin.instanceID)
        for new in [version, ticket, digest] { XCTAssertNotEqual(call.approvalArguments, invocation(new).approvalArguments) }
        XCTAssertNotEqual(invocation(origin).requestID, invocation(origin).requestID)
    }
    func testStrictScannerRejectsDuplicateEscapedKeysAndBudgets() throws {
        for text in [#"{"x":1,"x":2}"#, #"{"x":1,"\u0078":2}"#, #"{"x":NaN}"#, #"{"x":1e9999}"#, "{} []", #"{"x":"\q"}"#,
                     String(repeating: "[", count: 18) + "0" + String(repeating: "]", count: 18),
                     "[" + Array(repeating: "0", count: 4097).joined(separator: ",") + "]",
                     #"{"x":""# + String(repeating: "a", count: 65536) + #""}"#] {
            XCTAssertThrowsError(try AgentPluginWire.parse(text), text.prefix(70).description)
        }
        XCTAssertEqual(try AgentPluginWire.parse(#"{"中文":[null,false,1,"好"]}"#)["中文"], .array([.null, .bool(false), .number(1), .string("好")]))
    }
    func testToolResultCannotForgeOriginOrReplaceArguments() throws {
        let call = invocation(binding)
        let result: JSONValue = .object(["pluginID": .string(call.binding.pluginID), "reviewDigest": .string(call.binding.reviewDigest), "text": .string("中文结果"), "isError": .bool(false)])
        _ = try call.result(AgentPluginWire.text(result))
        guard case var .object(fields) = result else { return XCTFail() }
        for key in ["pluginID", "reviewDigest", "text", "isError"] {
            var bad = fields; bad.removeValue(forKey: key)
            XCTAssertThrowsError(try call.result(AgentPluginWire.text(.object(bad))))
        }
        fields["arguments"] = .object([:])
        XCTAssertThrowsError(try call.result(AgentPluginWire.text(.object(fields))))
        fields.removeValue(forKey: "arguments"); fields["pluginID"] = .string("another.plugin")
        XCTAssertThrowsError(try call.result(AgentPluginWire.text(.object(fields))))
    }
    func testFourHooksOnlyAcceptTheirOwnDataAndConsistentBlock() throws {
        for hook in AgentPluginHook.allCases {
            let call = invocation(binding, hook: hook)
            let key = hook == .preToolUse ? "reason" : hook == .beforePrompt ? "prompt" : "note"
            let annotation: JSONValue = .object(["pluginID": .string(call.binding.pluginID), "reviewDigest": .string(call.binding.reviewDigest),
                "event": .string(hook.rawValue), "value": .object([key: .string("附注")])])
            _ = try call.result(AgentPluginWire.text(.object(["blocked": .bool(false), "annotations": .array([annotation])])))
            XCTAssertThrowsError(try call.result(AgentPluginWire.text(.object(["blocked": .bool(true), "annotations": .array([annotation])]))))
            XCTAssertThrowsError(try call.result(#"{"blocked":false,"annotations":[],"arguments":{}}"#))
            XCTAssertThrowsError(try call.result(#"{"blocked":1,"annotations":[]}"#))
        }
    }
    func testInvalidSessionAndNonObjectInputsAreRejected() {
        XCTAssertThrowsError(try invocation(binding, arguments: "[]").validate())
        XCTAssertThrowsError(try AgentPluginInvocation(sessionID: "other", toolCallID: "x", binding: binding, member: "echo", argumentsJSON: "{}").validate())
    }
}
