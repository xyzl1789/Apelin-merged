import ApelinCore
import Foundation

/// A call in the trace reads as its arguments by name, each string as
/// itself, then its result; what is not a JSON object shows as it came.
func checkToolCallDetail() {
    func json(_ values: [String: JSONValue]) -> String {
        String(decoding: (try? JSONCoding.encode(JSONValue.object(values))) ?? Data(), as: UTF8.self)
    }

    let source = "#include <stdio.h>\nint main(void) {\n    printf(\"Line 175\\n\");\n}\n"
    let arguments = json([
        "reason": .string("Write the program"),
        "path": .string("Sources/main.c"),
        "content": .string(source),
    ])
    precondition(!arguments.contains("\n"), "the relay's arguments are one line, as the trace receives them")
    let written = ToolCallDetail(
        detail: arguments + "\n\n" + "Created Sources/main.c (68 bytes, +4 -0)",
        title: "Write Sources/main.c",
    )
    precondition(written.sections.map(\.name) == ["reason", "path", "content", String(localized: "Result")],
                 "the reason, the short values, the long ones, then the result: \(written.sections.map(\.name))")
    precondition(written.sections[2].value == source, "a file's content reads as the file: its line breaks and quotes")
    precondition(written.sections[3].value == "Created Sources/main.c (68 bytes, +4 -0)")
    precondition(written.text == "reason\nWrite the program\n\npath\nSources/main.c\n\ncontent\n" + source
        + "\n\n" + String(localized: "Result") + "\nCreated Sources/main.c (68 bytes, +4 -0)")

    let titled = ToolCallDetail(detail: json(["reason": .string("Build it"), "configuration": .string("debug")]), title: "Build it")
    precondition(titled.sections.map(\.name) == ["configuration"], "a reason that repeats the title is left out")
    precondition(ToolCallDetail(detail: arguments, title: "Write").sections.count == 3, "no result yet, no result section")

    let values = ToolCallDetail(detail: json([
        "lines": .array([.number(1), .number(20)]),
        "recursive": .bool(true),
        "limit": .number(5),
        "filter": .object(["kind": .string("file")]),
        "missing": .null,
    ]), title: "List files")
    precondition(values.sections.map(\.value) == ["{\"kind\":\"file\"}", "5", "[1,20]", "null", "true"],
                 "anything but a string as compact JSON: \(values.sections.map(\.value))")

    let notObject = "[\"make\",\"-j2\"]\n\nBuilt"
    precondition(ToolCallDetail(detail: notObject, title: "Run").sections == [.init(name: nil, value: notObject, isResult: false)])
    let garbled = "{\"path\": \"Sour\n\nUnable to read the arguments"
    precondition(ToolCallDetail(detail: garbled, title: "Read").text == garbled, "unreadable arguments show as they came")
    precondition(ToolCallDetail(detail: "\n\nDone", title: "Respring").sections == [.init(name: String(localized: "Result"), value: "Done", isResult: true)],
                 "a call without arguments shows its result")
    precondition(ToolCallDetail(detail: "", title: "Respring").sections.isEmpty)
    precondition(ToolCallDetail(detail: "{}\n\n", title: "Respring").sections.isEmpty, "an empty result adds nothing")

    // A command's colours are not its words: the escapes go, the text stays.
    let coloured = ToolCallDetail(
        detail: "{\"reason\":\"Build\"}\n\n\u{1B}[31merror\u{1B}[0m: no such file",
        title: "Build",
    )
    precondition(coloured.sections.last?.value == "error: no such file",
                 "escape sequences are dropped: \(coloured.sections.last?.value ?? "nil")")
    // 测量使用原文的安全前缀，不因长日志、组合字符或 CRLF 改写显示内容。
    precondition(ToolCallDetail.sizingText("", lines: 3).isEmpty)
    precondition(ToolCallDetail.sizingText("甲乙", lines: 0).isEmpty)
    precondition(ToolCallDetail.sizingText("甲乙", lines: 3) == "甲乙")
    precondition(ToolCallDetail.sizingText("甲\n乙\n丙\n丁", lines: 2) == "甲\n乙")
    precondition(ToolCallDetail.sizingText("甲\r\n乙\r\n丙", lines: 2) == "甲\r\n乙")
    precondition(ToolCallDetail.sizingText("👨‍👩‍👧‍👦\ne\u{301}\n尾", lines: 2) == "👨‍👩‍👧‍👦\ne\u{301}")
    let log = String(repeating: "输出\n", count: 20_000)
    precondition(ToolCallDetail.sizingText(log, lines: 3) == "输出\n输出\n输出")
    precondition(log.hasSuffix("输出\n"), "测量前缀不改变原文")
    let unbroken = String(repeating: "x", count: 20_000)
    precondition(ToolCallDetail.sizingText(unbroken, lines: 3) == unbroken,
                 "没有足够硬换行时仍交给限行标签测高")
    let lateBreaks = String(repeating: "x", count: 4096) + "\n甲\n乙\n"
    precondition(ToolCallDetail.sizingText(lateBreaks, lines: 2) == lateBreaks,
                 "前缀扫描有界，不能擅自丢掉未扫描部分")
    print("ok: a call in the trace reads as its arguments by name and its result, strings as themselves")
}
