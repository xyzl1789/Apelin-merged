import ApelinCore
import ApelinProtocol
import Foundation

/// Queued messages a stopped run never took go back to the composer whole —
/// text and files, oldest first — ahead of what was typed since, which
/// stays; the draft keeps its id.
func checkDroppedMessages() {
    func queued(_ seq: UInt64, _ id: UUID, _ text: String, files: [String] = []) -> TaskEvent {
        let attachments = files.map { path -> JSONValue in
            .object(["path": .string(path), "name": .string(path), "mimeType": .string("text/plain")])
        }
        return TaskEvent(seq: EventSeq(seq), kind: "queued", time: Date(timeIntervalSince1970: Double(seq)), payload: .object([
            "id": .string(id.uuidString), "text": .string(text), "attachments": .array(attachments),
        ]))
    }

    let notes = ComposerAttachment(name: "notes.md", data: Data("notes".utf8), text: "notes")
    let log = ComposerAttachment(name: "build.log", data: Data("log".utf8), text: "log")
    let files = ["Attachments/notes": notes, "Attachments/log": log]
    func read(_ item: AgentAttachment) -> ComposerAttachment? {
        files[item.path]
    }

    let first = UUID(), second = UUID(), taken = UUID()
    let events = [
        queued(1, first, "Build it", files: ["Attachments/notes"]),
        queued(2, taken, "Taken by the run"),
        TaskEvent(seq: EventSeq(3), kind: "prompt", time: Date(timeIntervalSince1970: 3), payload: .object([
            "id": .string(taken.uuidString), "text": .string("Taken by the run"),
        ])),
        queued(4, second, "And test it", files: ["Attachments/log"]),
    ]

    let empty = ComposerDraft()
    let both = DroppedMessages.returning([second, first], from: events, to: empty, attachment: read)
    precondition(both?.draft.text == "Build it\n\nAnd test it", "both, in the order they were sent: \(both?.draft.text ?? "nil")")
    precondition(both?.draft.attachments == [notes, log], "with the files they carried")
    precondition(both?.draft.id == empty.id && both?.messages == 2 && both?.attachmentsLeftOut == 0)

    let keptByHost = DroppedMessages.returning([first], stillQueued: [first], from: events, to: empty, attachment: read)
    precondition(keptByHost == nil, "a message requeued by the host stays out of the composer")
    let mixedReturn = DroppedMessages.returning(
        [first, second], stillQueued: [first], from: events, to: empty, attachment: read,
    )
    precondition(mixedReturn?.draft.text == "And test it" && mixedReturn?.messages == 1,
                 "only messages absent from the latest pending queue return to the composer")

    let typed = ComposerDraft(text: "Typed later", attachments: [ComposerAttachment(name: "shot.png", data: Data([1]), isImage: true)])
    let merged = DroppedMessages.returning([first], from: events, to: typed, attachment: read)
    precondition(merged?.draft.text == "Build it\n\nTyped later", "what was typed since stays, after it: \(merged?.draft.text ?? "nil")")
    precondition(merged?.draft.attachments == [notes] + typed.attachments && merged?.draft.id == typed.id)

    let attachmentOnly = ComposerDraft(attachments: [notes])
    let intoFiles = DroppedMessages.returning([second], from: events, to: attachmentOnly, attachment: read)
    precondition(intoFiles?.draft.text == "And test it" && intoFiles?.draft.attachments == [log, notes],
                 "a draft of files alone adds no blank line")

    let gone = DroppedMessages.returning([first, second], from: events, to: empty) { $0.path == "Attachments/log" ? nil : read($0) }
    precondition(gone?.draft.text == "Build it\n\nAnd test it" && gone?.draft.attachments == [notes],
                 "a file that no longer reads is left out")
    precondition(gone?.attachmentsLeftOut == 1, "and counted, so the reader is told")

    let again = events + [queued(5, first, "Build it", files: ["Attachments/notes"])]
    precondition(DroppedMessages.returning([first], from: again, to: empty, attachment: read)?.draft.text == "Build it",
                 "a message queued twice under one id goes back once")
    precondition(DroppedMessages.returning([UUID()], from: events, to: typed, attachment: read) == nil,
                 "an id no queued message has puts nothing back")
    let remoteID = UUID()
    let remote = event(6, "queued", ["id": .string(remoteID.uuidString), "from": .string("other-chat"), "text": .string("Agent task")])
    precondition(DroppedMessages.returning([remoteID], from: [remote], to: typed, attachment: read) == nil,
                 "another conversation's follow-up is never returned to the reader's composer")
    let mixed = DroppedMessages.returning([first, remoteID], from: events + [remote], to: typed, attachment: read)
    precondition(mixed?.draft.text == "Build it\n\nTyped later" && mixed?.messages == 1)
    print("ok: dropped queued messages go back to the composer with their files, ahead of what was typed since")
}

func checkVideoAttachments() {
    precondition(VideoFramePlan.times(duration: nil) == [0] && VideoFramePlan.times(duration: .infinity) == [0] && VideoFramePlan.times(duration: 0) == [0] && VideoFramePlan.times(duration: -3) == [0])
    precondition(VideoFramePlan.times(duration: 0.1) == [0.05] && VideoFramePlan.times(duration: 2) == [0.25, 0.75, 1.25, 1.75] && VideoFramePlan.times(duration: 1e300).count == AgentVideoPart.maximumFrames)
    let hour = VideoFramePlan.times(duration: 3600)
    precondition(hour.count == 8 && hour.first == 225 && hour.last == 3375 && VideoFramePlan.tolerance(duration: 3600, count: 8) == 112.5 && VideoFramePlan.tolerance(duration: nil, count: 1) == nil)
    precondition(AgentVideoPart.evenly(Array(0 ..< 8), keeping: 4) == [1, 3, 5, 7] && AgentVideoPart.evenly([1, 2], keeping: 5) == [1, 2] && AgentVideoPart.evenly([1, 2, 3], keeping: 1) == [2] && AgentVideoPart.evenly([1], keeping: 0).isEmpty)
    precondition(VideoFramePlan.frameName(video: "My clip.mov", time: 63.46) == "My clip at 1m03.5s.jpg" && VideoFramePlan.timeText(59.96) == "1m00.0s" && VideoFramePlan.timeText(.nan) == "0m00.0s")
    precondition(VideoFramePlan.frameName(video: String(repeating: "长", count: 300) + ".mp4", time: 4).utf8.count <= 255)
    precondition(VideoFramePlan.isWorthExporting(estimatedBytes: 0, limit: 100) && VideoFramePlan.isWorthExporting(estimatedBytes: 110, limit: 100) && !VideoFramePlan.isWorthExporting(estimatedBytes: 111, limit: 100))

    func video(_ name: String, frames: Int = 8, file: Bool = true) -> ComposerAttachment {
        ComposerAttachment(name: name, data: Data((file ? name : "").utf8), video: ComposerVideo(duration: 8, frames: (0 ..< frames).map { .init(time: Double($0) + 0.5, data: Data([UInt8($0)])) }))
    }
    func sent(_ attachments: [ComposerAttachment]) -> (saved: [AgentAttachment], files: [String: ComposerAttachment]) {
        var files: [String: ComposerAttachment] = [:]
        let saved = ComposerAttachment.wireParts(of: attachments).enumerated().map { index, part in
            files["Attachments/\(index)"] = part.file
            return AgentAttachment(path: "Attachments/\(index)", name: part.file.name, mimeType: part.file.isImage ? "image/jpeg" : "video/mp4", video: part.video)
        }
        return (saved, files)
    }
    let notes = ComposerAttachment(name: "notes.md", data: Data("notes".utf8), text: "notes"), clip = video("clip.mov"), long = video("long.mov", frames: 3, file: false)
    let mixed = [notes, clip, long, clip], wire = sent(mixed)
    let fromWire: (AgentAttachment) -> ComposerAttachment? = { wire.files[$0.path] }
    precondition(wire.saved.count == 1 + 9 + 3 + 9 && AgentPromptRequest.attachmentCount(wire.saved.map(\.video)) == 4)
    precondition(ComposerAttachment.merging(wire.saved, read: fromWire) == mixed)
    precondition(ComposerAttachment.merging(wire.saved) { $0.path == "Attachments/1" ? nil : fromWire($0) }[1].video?.frames.count == 8)

    let events = [event(1, "prompt", ["id": .string(UUID().uuidString), "text": .string("Look"), "attachments": try! JSONValue(encoding: wire.saved)]), event(2, "finished")]
    precondition(ChatTranscript(events: events, attachment: fromWire).messages.first { $0.role == .user }?.attachments == mixed)
    let damaged: JSONValue = .object(["path": .string("Attachments/clip"), "name": .string("clip.mov"),
                                      "mimeType": .string("video/quicktime"), "video": .string("bad")])
    let restored = ChatTranscript.attachments(in: .array([try! JSONValue(encoding: wire.saved[0]), damaged,
                                                          try! JSONValue(encoding: wire.saved[2])]))
    precondition(restored.count == 3 && restored[0] == wire.saved[0] && restored[2] == wire.saved[2])
    precondition(restored[1].name == "clip.mov" && restored[1].video == nil)

    let full = (0 ..< 8).map { video("\($0).mov") }, crowded = sent(full)
    let request = AgentPromptRequest(sessionID: "s", text: "t", attachments: crowded.saved.enumerated().map { AgentInputAttachment(descriptor: DescriptorSlot(index: $0), name: $1.name, mimeType: $1.mimeType, video: $1.video) })
    precondition(crowded.saved.count == 64 && request.isWithinAttachmentLimits && ComposerAttachment.merging(crowded.saved) { crowded.files[$0.path] }.allSatisfy { $0.video?.frames.count == 7 && !$0.data.isEmpty })

    let old = try? JSONDecoder().decode(ComposerDraft.self, from: Data(#"{"id":"\#(UUID().uuidString)","text":"Hi","attachments":[{"id":"\#(UUID().uuidString)","name":"a.png","data":"AQ==","isImage":true}]}"#.utf8))
    precondition(old?.attachments.first?.name == "a.png" && old?.attachments.first?.video == nil)
    let draft = ComposerDraft(text: "Hi", attachments: [clip])
    precondition((try? JSONDecoder().decode(ComposerDraft.self, from: JSONEncoder().encode(draft)))?.attachments == draft.attachments)

    let id = UUID(), queued = [event(1, "queued", ["id": .string(id.uuidString), "text": .string("Look"), "attachments": events[0].payload!["attachments"]!])]
    let back = DroppedMessages.returning([id], from: queued, to: ComposerDraft(), attachment: fromWire)
    let lost = DroppedMessages.returning([id], from: queued, to: ComposerDraft()) { $0.video == nil ? nil : fromWire($0) }
    precondition(back?.draft.attachments == mixed && back?.attachmentsLeftOut == 0 && lost?.draft.attachments == Array(mixed.dropFirst()) && lost?.attachmentsLeftOut == 1)
    var disk = clip
    disk.data = Data()
    disk.storedFile = UUID()
    disk.storedBytes = 8192
    let stored = sent([disk])
    precondition(stored.saved.count == 9)
    precondition(ComposerAttachment.merging(stored.saved) { stored.files[$0.path] } == [disk])
}
