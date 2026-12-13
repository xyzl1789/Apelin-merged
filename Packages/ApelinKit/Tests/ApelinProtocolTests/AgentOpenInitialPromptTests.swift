import ApelinProtocol
import XCTest

final class AgentOpenInitialPromptTests: XCTestCase {
    func testPromptKeepsOriginalTaskAndAcceptsLegacyInput() throws {
        let task = TaskID.make()
        let prompt = AgentPromptRequest(sessionID: "chat", text: "继续", expectedTask: task)
        let decoded = try JSONDecoder().decode(AgentPromptRequest.self, from: JSONEncoder().encode(prompt))
        XCTAssertEqual(decoded.expectedTask, task)
        let legacy = Data(#"{"sessionID":"chat","text":"继续"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(AgentPromptRequest.self, from: legacy).expectedTask)
    }

    func testRewindKeepsOriginalTaskAndAcceptsLegacyInput() throws {
        let task = TaskID.make()
        let message = UUID()
        let rewind = AgentRewindRequest(sessionID: "chat", messageID: message, truncate: false, expectedTask: task)
        let decoder = JSONDecoder()
        let decoded = try decoder.decode(AgentRewindRequest.self, from: JSONEncoder().encode(rewind))
        XCTAssertEqual(decoded.expectedTask, task)
        XCTAssertEqual(decoded.messageID, message)
        XCTAssertFalse(decoded.truncate)
        let legacy = Data(#"{"sessionID":"chat","messageID":"\#(message.uuidString)","truncate":true}"#.utf8)
        let old = try decoder.decode(AgentRewindRequest.self, from: legacy)
        XCTAssertNil(old.expectedTask)
        XCTAssertEqual(old.messageID, message)
        XCTAssertTrue(old.truncate)
    }

    func testStopAndResumeKeepTheirOriginalTask() throws {
        let task = TaskID.make()
        let stop = AgentAbortRequest(sessionID: "chat", expectedTask: task)
        let resume = AgentQueueRequest(sessionID: "chat", action: .resume, expectedTask: task)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(AgentAbortRequest.self, from: encoder.encode(stop)).expectedTask, task)
        XCTAssertEqual(try decoder.decode(AgentQueueRequest.self, from: encoder.encode(resume)).expectedTask, task)
        let oldStop = Data(#"{"sessionID":"chat"}"#.utf8)
        let oldResume = Data(#"{"sessionID":"chat","action":"resume"}"#.utf8)
        XCTAssertNil(try decoder.decode(AgentAbortRequest.self, from: oldStop).expectedTask)
        XCTAssertNil(try decoder.decode(AgentQueueRequest.self, from: oldResume).expectedTask)
    }

    func testFirstPromptKeepsItsMessageIDAndRunModeAcrossTheWire() throws {
        let id = UUID()
        let request = AgentOpenRequest(
            projectName: "Example",
            approvalMode: .relaxed,
            prompt: "Start the task",
            runMode: .plan,
            messageID: id,
        )

        let encoded = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(AgentOpenRequest.self, from: encoded)

        XCTAssertEqual(decoded.prompt, "Start the task")
        XCTAssertEqual(decoded.runMode, .plan)
        XCTAssertEqual(decoded.messageID, id)
    }
}
