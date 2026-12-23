import Foundation

/// 启动回调在主线程执行，测试也只在同一隔离域记录和读取预览。
@MainActor
private final class WorkspacePreviewLog {
    var values: [ChatWorkspaceActivity] = []
}

/// A conversation's storage: the record without its events, the events beside
/// it, the one-time move out of a record that still carries them, and what a
/// launch cut off between the two reads. Run by `Scripts/test-chat-store.sh
/// --device` on the device's own toolchain.
func checkChatStore(_ scratch: URL, check: (Bool, String) -> Void) async throws {
    let home = scratch.appendingPathComponent("store-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let folder = DataFolder(root: home)
    let chats = folder.root.appendingPathComponent("Chats")
    try FileManager.default.createDirectory(at: chats, withIntermediateDirectories: true)
    func recordURL(_ id: UUID) -> URL { chats.appendingPathComponent(id.uuidString + ".json") }
    func eventsURL(_ id: UUID) -> URL { chats.appendingPathComponent(id.uuidString + ".events.jsonl") }
    func event(_ number: UInt64, _ kind: String = "prompt") -> TaskEvent {
        TaskEvent(seq: EventSeq(number), kind: kind, payload: .object(["text": .string("e\(number)")]))
    }

    // 独立目录中走真实的存储、索引校验和启动读取，不使用应用数据或人为构造索引。
    do {
        let temporary = scratch.appendingPathComponent("workspace-preview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        guard let path = CanonicalPath.resolve(temporary.path) else { throw CocoaError(.fileReadNoSuchFile) }
        let isolated = DataFolder(root: URL(fileURLWithPath: path, isDirectory: true))
        let directory = isolated.root.appendingPathComponent("Chats")
        let writer = ChatStore(folder: isolated)
        func chat(_ name: String?, _ time: TimeInterval) -> ChatRecord {
            ChatRecord(summary: .untitled(lastInteraction: Date(timeIntervalSince1970: time), projectName: name))
        }
        let selected = chat("Selected", 10)
        let remembered = chat("Notes", 20)
        let discard = chat("Notes", 90)
        var running = chat("Clock", 30)
        running.summary.isWorking = true
        running.events = [event(1)]
        var sending = chat(nil, 100)
        sending.sending = [ComposerDraft(text: "待发送")]
        for row in [selected, remembered, discard, running, sending] {
            try await writer.save(row, revision: 1)
        }
        let previews = await MainActor.run { WorkspacePreviewLog() }
        let observe: @MainActor @Sendable (ChatWorkspaceActivity) -> Void = { previews.values.append($0) }
        let launch = try await ChatStore(folder: isolated).loadForLaunch(
            selected: selected.summary.id, keeping: [remembered.summary.id], workspacePreview: observe,
        )
        let received = await previews.values
        let expected = ChatWorkspaceActivity([selected.summary, remembered.summary, running.summary, sending.summary])
        check(received.count == 1 && received.first?.latest == expected.latest, "预览按每项目最近交互排序，过滤待清理的空会话和普通聊天")
        check(received.first?.running.isEmpty == true && expected.running["Clock"] == 1, "索引预览不恢复旧运行数")
        check(launch.records.count == 5 && !launch.skippedRecord && launch.unreadable.isEmpty, "预览不删除记录或改变完整读取结果")
        check(launch.deferredIDs == Set([remembered.summary.id, discard.summary.id, running.summary.id]), "仅选中项和待发送项立即读取会话头")
        check(launch.eventCounts[running.summary.id] == 1 && launch.records.allSatisfy { $0.events.isEmpty }, "历史仍按需加载")
        check(launch.records.first { $0.summary.id == sending.summary.id }?.sending?.first?.text == "待发送", "待发送草稿不被摘要替代")

        // 追加合法空白改变大小，即使文件系统时间戳精度低也能稳定触发失效。
        let head = directory.appendingPathComponent(selected.summary.id.uuidString + ".json")
        var data = try Data(contentsOf: head)
        data.append(0x20)
        try data.write(to: head, options: .atomic)
        let staleHead = try await ChatStore(folder: isolated).loadForLaunch(selected: selected.summary.id, workspacePreview: observe)
        check(staleHead.records.count == 5 && staleHead.unreadable.isEmpty, "选中项的头已变化时仍可走完整读取")
        try ChatEventsFile.append([event(2)], for: running.summary.id, in: directory)
        let staleEvents = try await ChatStore(folder: isolated).loadForLaunch(selected: nil, workspacePreview: observe)
        check(!staleEvents.deferredIDs.contains(running.summary.id) && staleEvents.deferredIDs.contains(remembered.summary.id),
              "单项事件变动只让该项退出懒加载")
        let mismatched = directory.appendingPathComponent(UUID().uuidString + ".json")
        try data.write(to: mismatched, options: .atomic)
        let wrongID = try await ChatStore(folder: isolated).loadForLaunch(selected: nil, workspacePreview: observe)
        check(wrongID.skippedRecord && wrongID.records.count == 5, "会话头与文件名不一致时不产生重复条目")
        check(try Data(contentsOf: mismatched) == data, "身份不符的源文件保留原样")
        try FileManager.default.removeItem(at: mismatched)
        let skipped = directory.appendingPathComponent(UUID().uuidString + ".json")
        try FileManager.default.createDirectory(at: skipped, withIntermediateDirectories: false)
        let partial = try await ChatStore(folder: isolated).loadForLaunch(selected: nil, workspacePreview: observe)
        check(partial.skippedRecord && partial.records.count == 5, "无法读取的记录不影响其它会话，但目录不算完整")
        let finalCount = await previews.values.count
        check(finalCount == 1, "头过期、事件过期或目录不完整时均不交付部分排序")
    }

    // A record from before the split is moved out once, and reads back whole.
    let legacyID = UUID()
    var legacy = ChatRecord(summary: .untitled(lastInteraction: Date(), projectName: nil))
    legacy.summary.id = legacyID
    let key = UUID(), unused = UUID()
    let attachmentFiles = chats.appendingPathComponent("AttachmentFiles")
    try FileManager.default.createDirectory(at: attachmentFiles, withIntermediateDirectories: false)
    for id in [key, unused] { try Data([21]).write(to: attachmentFiles.appendingPathComponent(id.uuidString)) }
    legacy.draft.attachments = [ComposerAttachment(name: "draft.bin", storedFile: key, storedBytes: 1)]
    legacy.events = [event(1), event(2)]
    try JSONEncoder().encode(legacy).write(to: recordURL(legacyID))
    var store = ChatStore(folder: folder)
    var loaded = try await store.load()
    check(loaded.records.count == 1 && loaded.unreadable.isEmpty, "a legacy record loads")
    check(loaded.records.first?.draft.attachments.first?.storedFile == key, "the attachment survives restart")
    check(try Data(contentsOf: attachmentFiles.appendingPathComponent(key.uuidString)) == Data([21]), "the referenced file survives cleanup")
    check(!FileManager.default.fileExists(atPath: attachmentFiles.appendingPathComponent(unused.uuidString).path), "orphan attachments are reclaimed")
    check(loaded.records.first?.events.map(\.seq.rawValue) == [1, 2], "its events come back in order")
    check(FileManager.default.fileExists(atPath: eventsURL(legacyID).path), "the split wrote the events file")
    let headText = String(decoding: try Data(contentsOf: recordURL(legacyID)), as: UTF8.self)
    check(!headText.contains("\"events\""), "the record no longer carries the events")
    check(headText.contains("\"eventCount\":2"), "the record counts them")

    // What a run added is appended, not rewritten.
    store = ChatStore(folder: folder)
    loaded = try await store.load()
    var grown = loaded.records[0]
    grown.events.append(event(3, "text"))
    try await store.save(grown, revision: 1)
    let appended = String(decoding: try Data(contentsOf: eventsURL(legacyID)), as: UTF8.self)
    check(appended.split(separator: "\n").count == 3, "a save appends the events it gained")
    store = ChatStore(folder: folder)
    loaded = try await store.load()
    check(loaded.records.first?.events.map(\.seq.rawValue) == [1, 2, 3], "the appended events read back")

    // History that went backwards is written out whole.
    store = ChatStore(folder: folder)
    loaded = try await store.load()
    var shrunk = loaded.records[0]
    shrunk.events = [event(1)]
    try await store.save(shrunk, revision: 2)
    let rewritten = String(decoding: try Data(contentsOf: eventsURL(legacyID)), as: UTF8.self)
    check(rewritten.split(separator: "\n").count == 1, "a shorter history replaces the file")
    store = ChatStore(folder: folder)
    loaded = try await store.load()
    check(loaded.records.first?.events.map(\.seq.rawValue) == [1], "the shortened history reads back")

    // A record with no events migrates to a head alone.
    let emptyID = UUID()
    var empty = ChatRecord(summary: .untitled(lastInteraction: Date(), projectName: nil))
    empty.summary.id = emptyID
    try JSONEncoder().encode(empty).write(to: recordURL(emptyID))
    store = ChatStore(folder: folder)
    loaded = try await store.load()
    check(loaded.records.count == 2, "an empty legacy record loads")
    check(!FileManager.default.fileExists(atPath: eventsURL(emptyID).path), "nothing is written for a chat with no events")
    check(
        String(decoding: try Data(contentsOf: recordURL(emptyID)), as: UTF8.self).contains("\"eventCount\":0"),
        "its head says none",
    )

    // Damage in the middle of the events costs that line alone: the
    // conversation opens, and its head is corrected to what the file holds.
    // One damaged line used to make the whole conversation unopenable.
    let brokenID = UUID()
    var broken = ChatRecord(summary: .untitled(lastInteraction: Date(), projectName: nil))
    broken.summary.id = brokenID
    broken.events = [event(1), event(2)]
    try JSONEncoder().encode(broken).write(to: recordURL(brokenID))
    _ = try await ChatStore(folder: folder).load()
    var lines = String(decoding: try Data(contentsOf: eventsURL(brokenID)), as: UTF8.self)
    lines = lines.replacingOccurrences(of: "\"seq\":1", with: "\"seq\":not-a-number")
    try Data(lines.utf8).write(to: eventsURL(brokenID))
    store = ChatStore(folder: folder)
    loaded = try await store.load()
    check(!loaded.unreadable.contains { $0.name.hasPrefix(brokenID.uuidString) }, "a broken event line keeps the record")
    check(
        loaded.records.first { $0.summary.id == brokenID }?.events.map(\.seq.rawValue) == [2],
        "the damaged line alone is dropped",
    )
    check(
        String(decoding: try Data(contentsOf: recordURL(brokenID)), as: UTF8.self).contains("\"eventCount\":1"),
        "the head is corrected to what the file holds",
    )

    // A head whose count is behind its file — a save that appended the events
    // and was cut off before it wrote the head — writes the history out whole
    // instead of appending lines the file already holds: the way a history used
    // to grow to several copies of itself, which no longer decoded.
    let behindID = UUID()
    var behindRecord = ChatRecord(summary: .untitled(lastInteraction: Date(), projectName: nil))
    behindRecord.summary.id = behindID
    behindRecord.events = [event(1), event(2), event(3)]
    try JSONEncoder().encode(behindRecord).write(to: recordURL(behindID))
    store = ChatStore(folder: folder)
    loaded = try await store.load()
    let history = loaded.records.first { $0.summary.id == behindID }?.events ?? []
    check(history.count == 3, "the history is on disk")
    // The head counts two while the file holds three.
    var stale = loaded.records.first { $0.summary.id == behindID }
    try await store.save(stale!, revision: 1, writesEvents: false, eventCount: 2)
    store = ChatStore(folder: folder)
    loaded = try await store.load(readingEvents: false)
    stale = loaded.records.first { $0.summary.id == behindID }
    stale?.events = history + [event(4)]
    try await store.save(stale!, revision: 2)
    check(
        try Data(contentsOf: eventsURL(behindID)).split(separator: 0x0A).count == 4,
        "a count behind the file appends nothing twice",
    )
    store = ChatStore(folder: folder)
    loaded = try await store.load()
    check(
        loaded.records.first { $0.summary.id == behindID }?.events.map(\.seq.rawValue) == [1, 2, 3, 4],
        "the history is exactly what was saved",
    )

    // A launch reads the head and how many events sit beside it, and no event
    // at all; a save of such a conversation writes the head alone.
    let readID = UUID()
    var whole = ChatRecord(summary: .untitled(lastInteraction: Date(), projectName: nil))
    whole.summary.id = readID
    whole.events = [event(1), event(2), event(3, "text")]
    try JSONEncoder().encode(whole).write(to: recordURL(readID))
    _ = try await ChatStore(folder: folder).load()
    store = ChatStore(folder: folder)
    let heads = try await store.load(readingEvents: false)
    let headOnly = heads.records.first { $0.summary.id == readID }
    check(headOnly?.events.isEmpty == true, "a launch reads no events")
    check(heads.eventCounts[readID] == 3, "a launch knows how many there are")
    let before = try Data(contentsOf: eventsURL(readID))
    if var renamed = headOnly {
        renamed.summary.title = "renamed"
        try await store.save(renamed, revision: 3, writesEvents: false, eventCount: 3)
    }
    check(try Data(contentsOf: eventsURL(readID)) == before, "a head-only save leaves the events alone")
    check(
        String(decoding: try Data(contentsOf: recordURL(readID)), as: UTF8.self).contains("\"eventCount\":3"),
        "the count it was told is kept",
    )
    store = ChatStore(folder: folder)
    let reread = try await store.load()
    check(reread.records.first { $0.summary.id == readID }?.events.count == 3, "the history is still there")
    check(reread.records.first { $0.summary.id == readID }?.summary.title == "renamed", "the head's change was written")

    // Deleting a conversation deletes both files.
    store = ChatStore(folder: folder)
    try await store.remove(legacyID)
    check(!FileManager.default.fileExists(atPath: recordURL(legacyID).path), "a delete removes the record")
    check(!FileManager.default.fileExists(atPath: eventsURL(legacyID).path), "a delete removes the events")

    // A launch restores the lineage between chats from the events that opened
    // another, so it scans a history for those alone (ChatEventsFile.scan)
    // rather than holding it (ChatRuntime.scanLineage).
    let scanID = UUID()
    var scanned = ChatRecord(summary: .untitled(lastInteraction: Date(), projectName: nil))
    scanned.summary.id = scanID
    scanned.events = [
        event(1),
        TaskEvent(
            seq: EventSeq(2),
            kind: AgentConversations.openedEventKind,
            payload: .object(["sessionID": .string("opened-one")]),
        ),
        event(3),
        event(4),
    ]
    try JSONEncoder().encode(scanned).write(to: recordURL(scanID))
    _ = try await ChatStore(folder: folder).load()
    let found = try ChatEventsFile.scan(AgentConversations.openedEventKind, for: scanID, in: chats)
    check(found.map(\.seq.rawValue) == [2], "a scan finds only the events that opened another")
    check(found.first?.payload?["sessionID"]?.stringValue == "opened-one", "a scan keeps the event whole")
    var torn = try Data(contentsOf: eventsURL(scanID))
    torn.append(contentsOf: Data("{\"seq\":9,\"kind\":\"\(AgentConversations.openedEventKind)\",\"payload\":".utf8))
    try torn.write(to: eventsURL(scanID))
    check(
        (try? ChatEventsFile.scan(AgentConversations.openedEventKind, for: scanID, in: chats))?.count == 1,
        "a scan drops the last line a write cut short",
    )

    let cachedScan = try ChatEventsFile.cachedScan(AgentConversations.openedEventKind, for: scanID, in: chats)
    check(!cachedScan.usedCache && cachedScan.events.map(\.seq.rawValue) == [2], "a cold lineage scan reads authoritative events")
    let scanCacheURL = chats.appendingPathComponent(scanID.uuidString + ".lineage-cache")
    check(FileManager.default.fileExists(atPath: scanCacheURL.path), "a bounded lineage projection is cached")
    let cachePermissions = try FileManager.default.attributesOfItem(atPath: scanCacheURL.path)[.posixPermissions] as? NSNumber
    check(cachePermissions?.intValue == 0o600, "the derived cache is private to its owner")
    let warmScan = try ChatEventsFile.cachedScan(AgentConversations.openedEventKind, for: scanID, in: chats)
    check(warmScan.usedCache && warmScan.events == cachedScan.events, "an unchanged lineage scan reuses its projection")
    try ChatEventsFile.append([
        TaskEvent(seq: EventSeq(5), kind: AgentConversations.openedEventKind,
                  payload: .object(["sessionID": .string("opened-two")])),
    ], for: scanID, in: chats)
    check(!FileManager.default.fileExists(atPath: scanCacheURL.path), "appending history invalidates its derived cache")
    let appendedScan = try ChatEventsFile.cachedScan(AgentConversations.openedEventKind, for: scanID, in: chats)
    check(!appendedScan.usedCache && appendedScan.events.map(\.seq.rawValue) == [2, 5], "a changed history rescans all lineage edges")
    try ChatEventsFile.write([
        TaskEvent(seq: EventSeq(6), kind: AgentConversations.openedEventKind,
                  payload: .object(["sessionID": .string("opened-three")])),
    ], for: scanID, in: chats)
    check(!FileManager.default.fileExists(atPath: scanCacheURL.path), "rewriting history invalidates its derived cache")
    try Data("not-json".utf8).write(to: scanCacheURL)
    let repairedScan = try ChatEventsFile.cachedScan(AgentConversations.openedEventKind, for: scanID, in: chats)
    check(!repairedScan.usedCache && repairedScan.events.map(\.seq.rawValue) == [6], "a corrupt derived cache falls back to the event log")
    check(try ChatEventsFile.cachedScan(AgentConversations.openedEventKind, for: scanID, in: chats).usedCache,
          "a rebuilt lineage projection is reusable")
    ChatEventsFile.remove(scanID, in: chats)
    check(!FileManager.default.fileExists(atPath: scanCacheURL.path), "deleting history also removes the derived cache")

    let linkedID = UUID()
    try ChatEventsFile.write([
        TaskEvent(seq: EventSeq(1), kind: AgentConversations.openedEventKind,
                  payload: .object(["sessionID": .string("opened-linked-cache")])),
    ], for: linkedID, in: chats)
    let linkedCacheURL = chats.appendingPathComponent(linkedID.uuidString + ".lineage-cache")
    let protectedTarget = scratch.appendingPathComponent("protected-lineage-target")
    let protectedBytes = Data("preserve".utf8)
    try protectedBytes.write(to: protectedTarget)
    try FileManager.default.createSymbolicLink(atPath: linkedCacheURL.path, withDestinationPath: protectedTarget.path)
    _ = try ChatEventsFile.cachedScan(AgentConversations.openedEventKind, for: linkedID, in: chats)
    check(try Data(contentsOf: protectedTarget) == protectedBytes, "a cache symlink is never followed or overwritten")
    ChatEventsFile.remove(linkedID, in: chats)
    check(try Data(contentsOf: protectedTarget) == protectedBytes, "removing history unlinks only its cache path")

    // A history big enough to be decoded in slices reads back exactly the
    // events it holds, in the file's order, and drops a damaged line the same
    // way a small one does.
    let bigID = UUID()
    var big = ChatRecord(summary: .untitled(lastInteraction: Date(), projectName: nil))
    big.summary.id = bigID
    big.events = (1 ... 4000).map { event(UInt64($0)) }
    try JSONEncoder().encode(big).write(to: recordURL(bigID))
    _ = try await ChatStore(folder: folder).load()
    let bigURL = eventsURL(bigID)
    check(try Data(contentsOf: bigURL).count > 256 * 1024, "the history is big enough to be read in slices")
    let bigRead = try ChatEventsFile.read(bigID, in: chats)
    let singleThreadRead = try ChatEventsFile.read(bigID, in: chats, parallelism: 1)
    check(bigRead.count == 4000, "a sliced read keeps every event")
    check(singleThreadRead == bigRead, "bounded parallel decode preserves exact event order and values")
    check(bigRead.map(\.seq.rawValue) == (1 ... 4000).map { UInt64($0) }, "a sliced read keeps the file's order")
    // A damaged line in the middle costs that line alone, wherever the slice
    // boundaries fall.
    var damaged = String(decoding: try Data(contentsOf: bigURL), as: UTF8.self)
    damaged = damaged.replacingOccurrences(of: "\"seq\":2000,", with: "\"seq\":broken,")
    try Data(damaged.utf8).write(to: bigURL)
    let damagedRead = try ChatEventsFile.read(bigID, in: chats)
    check(damagedRead.count == 3999, "a damaged line alone is dropped from a sliced read")
    check(!damagedRead.contains { $0.seq.rawValue == 2000 }, "the damaged event is the one that went")

    // 尾部预览跳过截断的开头和未写完的末行，只展示最后若干轮。
    let previewID = UUID()
    var previewData = Data(repeating: 0x78, count: 2 * 1024 * 1024 + 3)
    previewData.append(0x0A)
    for number in 1 ... 30 {
        previewData.append(try JSONCoding.encode(event(UInt64(number))))
        previewData.append(0x0A)
    }
    previewData.append(contentsOf: Data("{\"seq\":31,".utf8))
    try previewData.write(to: eventsURL(previewID))
    let preview = try ChatEventsFile.readPreview(previewID, in: chats)
    check(preview.map(\.seq.rawValue) == (11 ... 30).map { UInt64($0) }, "预览只读最后二十轮，保留磁盘顺序")
    let afterPreview = try Data(contentsOf: eventsURL(previewID))
    check(afterPreview == previewData, "预览不更改完整历史")
    let smallPreview = try ChatEventsFile.readPreview(bigID, in: chats)
    check(smallPreview.isEmpty, "小文件直接走全量读取")

    // A torn last line is cut from the tail without reading the whole file,
    // so what is appended after it is the only thing the file gains.
    var withTorn = try Data(contentsOf: bigURL)
    let beforeTrim = withTorn.count
    withTorn.append(contentsOf: Data("{\"seq\":4001,\"kind\":\"prompt\",\"pay".utf8))
    try withTorn.write(to: bigURL)
    try ChatEventsFile.append([event(4002)], for: bigID, in: chats)
    let afterTrim = try Data(contentsOf: bigURL)
    check(afterTrim.count > beforeTrim, "the append landed after the torn line was cut")
    check(!String(decoding: afterTrim, as: UTF8.self).contains("4001"), "the torn line is gone")
    let trimmed = try ChatEventsFile.read(bigID, in: chats)
    check(trimmed.count == 4000, "the history reads back whole after a torn line was cut")
    check(trimmed.last?.seq.rawValue == 4002, "the appended event is the last one")
}
