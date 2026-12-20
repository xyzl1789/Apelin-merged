import Foundation

/// 验证逐步骤测高缓存：内容和布局状态改变才重测，且不同步骤互不串用。
func checkStepHeights() {
    var heights = ChatStepHeights<Int>()
    var measured: [UUID] = []
    let first = UUID()
    let second = UUID()

    func height(_ id: UUID, _ stamp: Int) -> CGFloat {
        heights.height(for: id, stamp: stamp) {
            measured.append(id)
            return CGFloat(stamp)
        }
    }

    precondition(height(first, 1) == 1)
    precondition(measured == [first], "步骤第一次读取时测量")
    precondition(height(first, 1) == 1)
    precondition(measured == [first], "相同布局状态直接读取缓存")
    precondition(height(first, 2) == 2)
    precondition(measured == [first, first], "步骤状态变化重新测量")
    precondition(height(second, 2) == 2)
    precondition(measured == [first, first, second], "不同步骤各有独立条目")
    precondition(heights.count == 2)
    heights.forget()
    precondition(heights.count == 0)
    precondition(height(first, 2) == 2)
    precondition(measured == [first, first, second, first], "清除缓存后重新测量")

    let ids = (0 ..< 3).map { _ in UUID() }
    var lru = ChatStepHeights<Int>(capacity: 2)
    _ = lru.height(for: ids[0], stamp: 0) { 10 }
    _ = lru.height(for: ids[1], stamp: 0) { 11 }
    _ = lru.height(for: ids[0], stamp: 0) { 99 }
    _ = lru.height(for: ids[2], stamp: 0) { 12 }
    precondition(lru.count == 2, "LRU 缓存不超过容量")
    precondition(lru.evictionCount == 1, "容量到顶只淘汰一个旧条目")
    var keptRecent = false
    _ = lru.height(for: ids[0], stamp: 0) {
        keptRecent = true
        return 99
    }
    precondition(!keptRecent, "最近使用的步骤应在容量淘汰时保留")
    var evictedOld = false
    _ = lru.height(for: ids[1], stamp: 0) {
        evictedOld = true
        return 11
    }
    precondition(evictedOld, "只淘汰最久未使用的步骤")

    struct Stamp: Equatable {
        var shape: ChatMessageShape
        var opened: Bool
        var width: CGFloat
        var textSize: String
    }
    var stateful = ChatStepHeights<Stamp>()
    var step = ChatMessage(id: first, role: .tool, text: "甲乙")
    var stamp = Stamp(shape: ChatMessageShape(step), opened: false, width: 320, textSize: "large")
    var measurements = 0
    func recordMeasurement(_ stamp: Stamp) {
        _ = stateful.height(for: first, stamp: stamp) {
            measurements += 1
            return CGFloat(measurements)
        }
    }
    recordMeasurement(stamp)
    recordMeasurement(stamp)
    precondition(measurements == 1)
    step.text = "丙丁"
    stamp.shape = ChatMessageShape(step)
    recordMeasurement(stamp)
    stamp.opened = true
    recordMeasurement(stamp)
    stamp.width = 280
    recordMeasurement(stamp)
    stamp.textSize = "accessibilityExtraLarge"
    recordMeasurement(stamp)
    precondition(measurements == 5, "同长度改文、展开、宽度和动态字体都会让缓存失效")
    print("通过：步骤测高缓存按内容与布局状态失效，容量内按最近使用淘汰")
}

func checkRowDelta() {
    func row(_ id: UUID, _ text: String) -> ChatMessage {
        ChatMessage(id: id, role: .assistant, text: text)
    }
    let first = UUID(), second = UUID(), third = UUID()
    let rows = [row(first, "甲"), row(second, "乙"), row(third, "丙")]
    precondition(ChatRowDelta.changed(rows, rows) == [])
    precondition(ChatRowDelta.changed([], []) == [])
    var tail = rows
    tail[2].text = "丙，继续生成"
    precondition(ChatRowDelta.changed(rows, tail) == [2])
    var head = rows
    head[0].text = "甲，已编辑"
    precondition(ChatRowDelta.changed(rows, head) == [0])
    var both = rows
    both[1].text = "乙，已编辑"
    both[2].text = "丙，已编辑"
    precondition(ChatRowDelta.changed(rows, both) == [1, 2])
    var all = rows
    for index in all.indices { all[index].text += "！" }
    precondition(ChatRowDelta.changed(rows, all) == [0, 1, 2])
    precondition(ChatRowDelta.changed(rows, all, limit: 2) == nil)
    let many = (0 ..< 12).map { row(UUID(), "第 \($0) 行") }
    let grown = many.map { row($0.id, $0.text + "，继续生成") }
    precondition(ChatRowDelta.changed(many, grown, limit: grown.count) == Array(grown.indices),
                 "单次批量布局可更新超过四行，结构仍不变")
    let moved = [row(second, "乙"), row(first, "甲"), row(third, "丙")]
    precondition(ChatRowDelta.changed(rows, moved) == nil)
    precondition(ChatRowDelta.changed(rows, Array(rows.dropLast())) == nil)
    precondition(ChatRowDelta.changed(rows, rows + [row(UUID(), "丁")]) == nil)
    precondition(ChatRowDelta.changed(rows, [row(UUID(), "甲"), rows[1], rows[2]]) == nil)
    print("通过：少量内容变化逐行更新，新增、移除、移动或大批变化仍完整比较")
}

@MainActor
func checkDocumentHeights() {
    ChatRowHeights.forget()
    let first = UUID(), second = UUID()
    ChatRowHeights.store(80, id: first, text: "甲乙", width: 320, textSize: "large")
    precondition(ChatRowHeights.height(id: first, text: "甲乙", width: 320, textSize: "large") == 80)
    ChatRowHeights.store(96, id: first, text: "甲乙丙", width: 320, textSize: "large")
    precondition(ChatRowHeights.height(id: first, text: "甲乙", width: 320, textSize: "large") == nil)
    precondition(ChatRowHeights.height(id: first, text: "甲乙丙", width: 320, textSize: "large") == 96,
                 "相同消息 ID 的新文本替换旧测量")
    precondition(ChatRowHeights.height(id: second, text: "甲乙", width: 320, textSize: "large") == nil)
    precondition(ChatRowHeights.height(id: first, text: "丙丁", width: 320, textSize: "large") == nil)
    precondition(ChatRowHeights.height(id: first, text: "甲乙", width: 280, textSize: "large") == nil)
    precondition(ChatRowHeights.height(id: first, text: "甲乙", width: 320, textSize: "accessibilityExtraLarge") == nil)
    ChatRowHeights.store(0, id: second, text: "空文档", width: 320, textSize: "large")
    precondition(ChatRowHeights.height(id: second, text: "空文档", width: 320, textSize: "large") == 0)
    for invalid in [CGFloat(-1), -.infinity, .infinity, .nan] {
        ChatRowHeights.store(invalid, id: second, text: "无效", width: 320, textSize: "large")
    }
    precondition(ChatRowHeights.height(id: second, text: "无效", width: 320, textSize: "large") == nil)
    for invalidWidth in [CGFloat(0), -1, .infinity, .nan] {
        ChatRowHeights.store(80, id: second, text: "无效宽度", width: invalidWidth, textSize: "large")
    }
    precondition(ChatRowHeights.height(id: second, text: "空文档", width: 320, textSize: "large") == 0,
                 "无效宽度不能替换原来有效的零高度")
    let recent = (0 ..< 193).map { _ in UUID() }
    ChatRowHeights.forget()
    for id in recent.prefix(192) {
        ChatRowHeights.store(72, id: id, text: "跨会话复用", width: 320, textSize: "large")
    }
    func cached(_ index: Int) -> CGFloat? {
        ChatRowHeights.height(id: recent[index], text: "跨会话复用", width: 320, textSize: "large")
    }
    precondition(cached(0) == 72)
    ChatRowHeights.store(72, id: recent[192], text: "跨会话复用", width: 320, textSize: "large")
    precondition(cached(0) == 72 && cached(1) == nil && cached(191) == 72 && cached(192) == 72,
                 "行高缓存满时只替换最久未用的记录")
    ChatRowHeights.forget()
    precondition(cached(0) == nil && cached(192) == nil)
    precondition(ChatRowHeights.height(id: first, text: "甲乙", width: 320, textSize: "large") == nil)
    print("通过：文档测高按消息、文本、宽度和动态字体隔离")
}

func checkActivityLine() {
    var summary = ChatMessage(role: .thinking(seconds: nil, tools: 0), text: "正在检查")
    precondition(ChatActivityContent.line(summary) == .thought("正在检查"))
    var call = ChatMessage(role: .tool, text: "读取文件")
    call.banner = ToolCallBanner(reason: "查看实现", tool: "file_read")
    summary.trace = [call]
    precondition(ChatActivityContent.line(summary) == .call(call.banner!, token: 1))
    let thought = ChatMessage(role: .thinking(seconds: nil, tools: 0), text: "继续分析")
    summary.trace.append(thought)
    precondition(ChatActivityContent.line(summary) == .thought("继续分析"))
    var repeated = call
    repeated.id = UUID()
    summary.trace.append(repeated)
    precondition(ChatActivityContent.line(summary) == .call(call.banner!, token: 2), "相同文案的下一调用仍要刷新")
    summary.foldsProcessSteps = true
    precondition(ChatActivityContent.line(summary) == .call(call.banner!, token: 2))
    precondition(ChatActivityContent.hasContent(summary))
    print("通过：当前活动行跟随最新思考和调用，重复调用由 token 区分")
}
