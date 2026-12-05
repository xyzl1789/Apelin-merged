import Foundation

/// 从固定 Luros 范围的 IR 引擎迁入；只处理能完整识别的标量指令和控制流。
/// 不改源码，不碰异常、协程、间接分支或未知 PHI；未命中时原文返回。
/// 这些是增加阅读成本的变换，不是加密或语义安全性的证明。
enum ObfuscationIRControlFlow {
    struct Options: Equatable {
        var bogusControlFlow = false
        var instructionSubstitution = false
        var isActive: Bool { bogusControlFlow || instructionSubstitution }
    }

    struct Report {
        var text: String
        var opaqueBranches = 0
        var substitutions = 0
        var skippedFunctions = 0
        var changed: Bool { opaqueBranches > 0 || substitutions > 0 }
    }

    /// 随机构建不复用对象缓存；测试可注入种子，以重现同一次改写。
    static func rewrite(
        _ text: String,
        options: Options,
        seed: [UInt8] = (0 ..< 8).map { _ in UInt8.random(in: .min ... .max) },
    ) -> Report {
        guard options.isActive else { return Report(text: text) }
        // 只生成原模块没有使用的命名空间；不能与全局、参数、SSA 值或块标签相撞。
        var serial = 0
        while text.contains("apelin.obf.\(serial).") { serial += 1 }
        let prefix = "apelin.obf.\(serial)."
        let opaque = "@\(prefix)state"
        var random = Random(seed: seed)
        var counter = 0
        let lines = text.components(separatedBy: "\n")
        let attributes = attributeGroups(lines)
        var nextAttribute = (attributes.keys.compactMap { Int($0.dropFirst()) }.max() ?? -1) + 1
        var relaxedGroups: [String: String] = [:]
        var generatedGroups: [String] = []
        var out: [String] = []
        var report = Report(text: text)
        var index = 0
        while index < lines.count {
            guard lines[index].hasPrefix("define ") else {
                out.append(lines[index]); index += 1; continue
            }
            var end = index + 1
            while end < lines.count, lines[end] != "}" { end += 1 }
            guard end < lines.count else { out.append(contentsOf: lines[index...]); break }
            let body = Array(lines[index ... end])
            if eligible(body, attributes: attributes), var blocks = blocks(body) {
                if options.instructionSubstitution {
                    for blockIndex in blocks.indices {
                        var instructions: [String] = []
                        for line in blocks[blockIndex].instructions {
                            if let replacement = substitute(line, prefix: prefix, counter: &counter, random: &random) {
                                instructions.append(contentsOf: replacement)
                                report.substitutions += 1
                            } else { instructions.append(line) }
                        }
                        blocks[blockIndex].instructions = instructions
                    }
                }
                var header = body[0]
                if options.bogusControlFlow {
                    let added = branches(&blocks, prefix: prefix, opaque: opaque,
                                         counter: &counter, random: &random)
                    report.opaqueBranches += added
                    if added > 0 {
                        header = relaxingMemory(header, attributes: attributes, next: &nextAttribute,
                                                groups: &relaxedGroups, generated: &generatedGroups)
                    }
                }
                out.append(header)
                for block in blocks {
                    if let labelLine = block.labelLine { out.append(labelLine) }
                    out.append(contentsOf: block.instructions)
                }
                out.append("}")
            } else {
                report.skippedFunctions += 1
                out.append(contentsOf: body)
            }
            index = end + 1
        }
        guard report.changed else { return report }
        if report.opaqueBranches > 0 {
            let value = Int32(bitPattern: UInt32(truncatingIfNeeded: random.next()))
            out.append("\(opaque) = private global i32 \(value), align 4")
        }
        out.append(contentsOf: generatedGroups)
        report.text = out.joined(separator: "\n")
        if !report.text.hasSuffix("\n") { report.text.append("\n") }
        return report
    }

    private struct Block {
        var labelLine: String?
        var label: String?
        var instructions: [String] = []
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func attributeGroups(_ lines: [String]) -> [String: String] {
        var out: [String: String] = [:]
        for line in lines where line.hasPrefix("attributes #") {
            let parts = line.split(separator: " ", maxSplits: 2)
            if parts.count == 3 { out[String(parts[1])] = line }
        }
        return out
    }

    /// 参数列表之后才是函数属性；不误删与属性同名的函数或参数。
    private static func signatureEnd(_ header: String) -> String.Index? {
        guard let start = header.range(of: "@" + identifier + "\\(", options: .regularExpression) else { return nil }
        var depth = 1
        var index = start.upperBound
        while index < header.endIndex {
            if header[index] == "(" { depth += 1 }
            if header[index] == ")" { depth -= 1 }
            index = header.index(after: index)
            if depth == 0 { return index }
        }
        return nil
    }

    private static func removingMemoryAttributes(_ text: String) -> String {
        // 把字符串属性作为整段保留，例如 "label"="readnone" 不是内存属性。
        let pattern = #""(?:\\.|[^"\\])*"|\bmemory\([^)]*\)|\b(?:readnone|readonly|argmemonly|inaccessiblememonly|inaccessiblemem_or_argmemonly|speculatable|nosync)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let ns = text as NSString
        var result = text
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let token = ns.substring(with: match.range)
            if !token.hasPrefix("\""), let range = Range(match.range, in: result) { result.removeSubrange(range) }
        }
        return result
    }

    private static func relaxingMemory(
        _ header: String, attributes: [String: String], next: inout Int,
        groups: inout [String: String], generated: inout [String],
    ) -> String {
        guard let end = signatureEnd(header) else { return header }
        var suffix = removingMemoryAttributes(String(header[end...]))
        for token in suffix.split(whereSeparator: { $0 == " " || $0 == "\t" }) where token.hasPrefix("#") {
            let name = String(token)
            guard let original = attributes[name], let equal = original.firstIndex(of: "=") else { continue }
            let payload = String(original[original.index(after: equal)...])
            let relaxed = removingMemoryAttributes(payload)
            guard relaxed != payload else { continue }
            let replacement: String
            if let existing = groups[name] { replacement = existing }
            else {
                replacement = "#\(next)"; next += 1
                groups[name] = replacement
                generated.append("attributes \(replacement) =" + relaxed)
            }
            suffix = suffix.replacingOccurrences(of: name + "\\b", with: replacement, options: .regularExpression)
        }
        return String(header[..<end]) + suffix
    }

    private static func eligible(_ body: [String], attributes: [String: String]) -> Bool {
        guard let header = body.first, header.hasSuffix("{"), !header.contains("@\""),
              !header.contains("%\""), signatureEnd(header) != nil else { return false }
        var attributeText = header
        // 属性组必须可解析；不能只扫描函数正文而漏掉 #N 中的 naked 等限制。
        for token in header.split(whereSeparator: { $0 == " " || $0 == "\t" }) where token.hasPrefix("#") {
            guard let group = attributes[String(token)] else { return false }
            attributeText += " " + group
        }
        let forbiddenAttributes = ["naked", "available_externally", "presplitcoroutine", "returns_twice", "convergent"]
        if forbiddenAttributes.contains(where: { matches(attributeText, "\\b" + $0 + "\\b") }) { return false }
        let forbidden = ["invoke", "landingpad", "catchswitch", "cleanuppad", "catchpad", "catchret",
                         "cleanupret", "resume", "musttail", "callbr", "indirectbr", "blockaddress"]
        for raw in body.dropFirst().dropLast() {
            let line = code(raw)
            if line.contains("llvm.coro.") || line.contains("llvm.experimental.deoptimize") { return false }
            if forbidden.contains(where: { matches(line, "\\b" + $0 + "\\b") }) { return false }
            // 不处理带转义或嵌入标点的引号标识符，也不猜内联汇编的边和约束。
            if line.contains("%\"") || line.contains("@\"") || matches(line, "\\basm\\b") { return false }
            if matches(line, "^\\s*uselistorder") { return false }
        }
        return true
    }

    private static func code(_ text: String) -> String {
        // eligible 拒绝带引号的标识符；字符串／汇编行不会进入可改写指令。
        String(text.prefix { $0 != ";" }).trimmingCharacters(in: .whitespaces)
    }

    private static let identifier = "[-a-zA-Z$._0-9]+"

    private static func blocks(_ body: [String]) -> [Block]? {
        var result = [Block(labelLine: nil, label: nil)]
        var labels: Set<String> = []
        for line in body.dropFirst().dropLast() {
            let trimmed = code(line)
            if matches(trimmed, "^" + identifier + ":$") {
                let label = String(trimmed.dropLast())
                guard labels.insert(label).inserted else { return nil }
                result.append(Block(labelLine: line, label: label))
            } else {
                // 未识别的标签或多行函数头不允许部分转换。
                if !line.isEmpty, line.first != " ", line.first != "\t", !trimmed.isEmpty,
                   !trimmed.hasPrefix(";") { return nil }
                result[result.count - 1].instructions.append(line)
            }
        }
        return result
    }

    private static func branches(
        _ blocks: inout [Block], prefix: String, opaque: String,
        counter: inout Int, random: inout Random,
    ) -> Int {
        var byLabel: [String: Int] = [:]
        for (index, block) in blocks.enumerated() {
            if let label = block.label { byLabel[label] = index }
        }
        let originalCount = blocks.count
        let budget = min(10, max(1, originalCount / 4))
        var count = 0
        for index in 0 ..< originalCount where count < budget {
            guard let predecessor = blocks[index].label,
                  let last = blocks[index].instructions.lastIndex(where: { !code($0).isEmpty }),
                  let target = branchTarget(blocks[index].instructions[last]),
                  let successor = byLabel[target], random.chance(45)
            else { continue }
            counter += 1
            let name = prefix + "edge.\(counter)"
            // 只有每个 PHI 都成功补边，才修改原分支；不能失败后带着半份 CFG 继续编译。
            guard let incoming = duplicateIncoming(blocks[successor].instructions,
                                                   predecessor: predecessor, newPredecessor: name) else { continue }
            let value = "%" + prefix + "v.\(counter)"
            let replacement = """
              \(value) = load volatile i32, ptr \(opaque), align 4
              \(value).peer = load volatile i32, ptr \(opaque), align 4
              \(value).next = add i32 \(value).peer, 1
              \(value).product = mul i32 \(value), \(value).next
              \(value).odd = and i32 \(value).product, 1
              \(value).take = icmp ne i32 \(value).odd, 0
              br i1 \(value).take, label %\(name), label %\(target)
            """
            // 两次易失读取不能合并；私有状态没有写入者，通常两值相同。
            // 即使外部调试器改变了它们，两条边仍携带完全相同的 PHI 值到达原后继。
            // 伪块也保留独立易失读，避免机器码分支折叠直接把两臂合并。
            let decoy = """
              \(value).decoy = load volatile i32, ptr \(opaque), align 4
              br label %\(target)
            """
            blocks[successor].instructions = incoming
            blocks[index].instructions[last] = replacement
            blocks.append(Block(labelLine: name + ":", label: name, instructions: [decoy]))
            count += 1
        }
        return count
    }

    private static func branchTarget(_ line: String) -> String? {
        let text = code(line)
        guard matches(text, "^br label %" + identifier + "$") else { return nil }
        return String(text.dropFirst("br label %".count))
    }

    /// 窄化到标量类型与简单值。向量、聚合、常量表达式、多行 PHI 和元数据保持原样。
    private static func duplicateIncoming(
        _ instructions: [String], predecessor: String, newPredecessor: String,
    ) -> [String]? {
        var out = instructions
        for (index, line) in instructions.enumerated() {
            let text = code(line)
            if text.isEmpty { continue }
            guard text.contains("= phi ") else { break }
            let pattern = "^(%" + identifier + " = phi (?:i[0-9]+|ptr|float|double) )(.+)$"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let headRange = Range(match.range(at: 1), in: text),
                  let entriesRange = Range(match.range(at: 2), in: text)
            else { return nil }
            let entries = String(text[entriesRange])
            let value = "(?:%" + identifier + "|@" + identifier + "|-?[0-9]+|true|false|null|undef|poison)"
            let entryPattern = "\\[\\s*(" + value + "),\\s*%(" + identifier + ")\\s*\\]"
            guard let entryRegex = try? NSRegularExpression(pattern: entryPattern) else { return nil }
            let ns = entries as NSString
            let found = entryRegex.matches(in: entries, range: NSRange(location: 0, length: ns.length))
            guard !found.isEmpty else { return nil }
            var cursor = 0
            var duplicate: String?
            for (position, item) in found.enumerated() {
                let separator = ns.substring(with: NSRange(location: cursor, length: item.range.location - cursor))
                    .trimmingCharacters(in: .whitespaces)
                guard separator == (position == 0 ? "" : ",") else { return nil }
                if ns.substring(with: item.range(at: 2)) == predecessor {
                    guard duplicate == nil else { return nil }
                    duplicate = ns.substring(with: item.range(at: 1))
                }
                cursor = item.range.location + item.range.length
            }
            guard ns.substring(from: cursor).trimmingCharacters(in: .whitespaces).isEmpty,
                  let duplicate else { return nil }
            out[index] = "  " + String(text[headRange]) + entries + ", [ \(duplicate), %\(newPredecessor) ]"
        }
        return out
    }

    /// 只接受无 poison／nowrap 标记的标量运算；未知标志、向量和元数据不作猜测。
    private static func substitute(
        _ line: String, prefix: String, counter: inout Int, random: inout Random,
    ) -> [String]? {
        let pattern = "^(%" + identifier + ") = (add|sub|xor|or|and|mul) (i8|i16|i32|i64) ([^, ]+), ([^, ]+)$"
        let text = code(line)
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        let ns = text as NSString
        let fields = (1 ... 5).map { ns.substring(with: match.range(at: $0)) }
        let (result, op, type, lhs, rhs) = (fields[0], fields[1], fields[2], fields[3], fields[4])
        func operand(_ value: String) -> Bool {
            matches(value, "^%" + identifier + "$") || matches(value, "^-?[0-9]+$")
        }
        guard operand(lhs), operand(rhs), lhs.hasPrefix("%") || rhs.hasPrefix("%"), random.chance(35) else { return nil }
        var out: [String] = []
        func emit(_ op: String, _ a: String, _ b: String) -> String {
            counter += 1
            let name = "%" + prefix + "tmp.\(counter)"
            out.append("  \(name) = \(op) \(type) \(a), \(b)")
            return name
        }
        func finish(_ op: String, _ a: String, _ b: String) -> [String] {
            out.append("  \(result) = \(op) \(type) \(a), \(b)")
            return out
        }
        switch op {
        case "add", "sub":
            let b = op == "sub" ? emit("sub", "0", rhs) : rhs
            let x = emit("xor", lhs, b)
            let a = emit("and", lhs, b)
            let shifted = emit("shl", a, "1")
            return finish("add", x, shifted)
        case "xor":
            let o = emit("or", lhs, rhs)
            let a = emit("and", lhs, rhs)
            return finish("sub", o, a)
        case "or":
            let x = emit("xor", lhs, rhs)
            let a = emit("and", lhs, rhs)
            return finish("add", x, a)
        case "and":
            let o = emit("or", lhs, rhs)
            let x = emit("xor", lhs, rhs)
            return finish("sub", o, x)
        case "mul":
            let constant = lhs.hasPrefix("%") ? rhs : lhs
            let other = lhs.hasPrefix("%") ? lhs : rhs
            guard other.hasPrefix("%"), let value = UInt64(constant), (3 ... 65535).contains(value),
                  let width = Int(type.dropFirst()) else { return nil }
            let bits = (0 ..< 16).filter { value & (UInt64(1) << $0) != 0 }
            guard (2 ... 3).contains(bits.count), bits.allSatisfy({ $0 < width }) else { return nil }
            var parts: [String] = []
            for bit in bits { parts.append(bit == 0 ? other : emit("shl", other, String(bit))) }
            var sum = parts[0]
            for part in parts.dropFirst().dropLast() { sum = emit("add", sum, part) }
            return finish("add", sum, parts[parts.count - 1])
        default: return nil
        }
    }

    /// 仅用于变换选点，不用于密码学；种子来自每次构建的系统随机源。
    private struct Random {
        private var state: UInt64
        init(seed: [UInt8]) {
            var value: UInt64 = 0x9E37_79B9_7F4A_7C15
            for byte in seed { value = (value ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
            state = value == 0 ? 0x2545_F491_4F6C_DD1D : value
        }
        mutating func next() -> UInt64 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return state
        }
        mutating func chance(_ percent: Int) -> Bool { Int(next() % 100) < percent }
    }
}
