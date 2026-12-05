import Foundation

/// LLVM IR 字符串保护：不改项目源文件，只在构建暂存的 `.ll` 中替换
/// 可安全识别的私有 C/Objective-C/Swift 字符串常量，并在函数入口按需解密一次。
/// Objective-C 运行时、Swift 反射、日志和相对指针依赖的常量不会被猜测改写。
enum StringObfuscation {
    struct Report {
        var text: String
        var strings: Int
        var failure: String? = nil
        var changed: Bool { strings > 0 }
    }

    private enum Payload {
        case bytes([UInt8])
        case words([UInt16])
    }

    private struct Entry {
        var original: String
        var name: String
        var length: Int
        var encryptedLength: Int
        var payload: Payload
        var key: [UInt8]
        var keyName: String
    }

    private static let bytePattern = #"^(@(?:\"[^\"]+\"|[-A-Za-z0-9_.$]+))\s*=\s*(?:private|internal)\s+(?:local_)?unnamed_addr\s+constant\s+\[(\d+)\s+x\s+i8\]\s+c\"((?:\\.|[^\"\\])*)\"(.*)$"#
    private static let wordPattern = #"^(@(?:\"[^\"]+\"|[-A-Za-z0-9_.$]+))\s*=\s*(?:private|internal)\s+(?:local_)?unnamed_addr\s+constant\s+\[(\d+)\s+x\s+i16\]\s+\[([^\]]*)\](.*)$"#

    static func rewriteLLVMIR(
        in text: String,
        randomBytes: (Int) -> [UInt8] = defaultRandomBytes,
    ) -> Report {
        let lines = text.components(separatedBy: "\n")
        guard let byteRegex = try? NSRegularExpression(pattern: bytePattern),
              let wordRegex = try? NSRegularExpression(pattern: wordPattern)
        else { return Report(text: text, strings: 0, failure: "无法初始化 LLVM IR 字符串解析器") }

        let protectedGlobals = protectedGlobalNames(in: lines)
        var entries: [Entry] = []
        var encryptedUnits = 0
        var usedNames = Set(lines.compactMap { line -> String? in
            guard line.first == "@", let equal = line.firstIndex(of: "=") else { return nil }
            return String(line[..<equal]).trimmingCharacters(in: .whitespaces)
        })
        var serial = 0
        func nextName() -> String {
            while true {
                let candidate = "@__apelin_string_\(serial)"
                serial += 1
                if usedNames.insert(candidate).inserted { return candidate }
            }
        }

        for line in lines {
            guard line.first == "@", !line.contains("__objc_"), !line.contains("__swift5_"),
                  !line.contains("llvm.metadata"), !line.contains("ptrtoint") else { continue }
            let range = NSRange(location: 0, length: (line as NSString).length)
            if let match = byteRegex.firstMatch(in: line, range: range), match.numberOfRanges == 5 {
                let ns = line as NSString
                let name = ns.substring(with: match.range(at: 1))
                let length = Int(ns.substring(with: match.range(at: 2))) ?? 0
                let body = ns.substring(with: match.range(at: 3))
                let tail = ns.substring(with: match.range(at: 4))
                guard !protectedGlobals.contains(name), isStringSection(tail, expected: "__TEXT,__cstring"),
                      length <= 4096, encryptedUnits + length <= 65_536,
                      let raw = parseBytes(body), raw.count == length else { continue }
                let encryptedLength = raw.last == 0 ? length - 1 : length
                guard encryptedLength >= 4 else { continue }
                encryptedUnits += length
                let key = normalizedKey(randomBytes(max(4, min(16, encryptedLength))), count: max(4, min(16, encryptedLength)))
                entries.append(Entry(
                    original: name,
                    name: nextName(),
                    length: length,
                    encryptedLength: encryptedLength,
                    payload: .bytes(raw),
                    key: key,
                    keyName: nextName(),
                ))
                continue
            }
            if let match = wordRegex.firstMatch(in: line, range: range), match.numberOfRanges == 5 {
                let ns = line as NSString
                let name = ns.substring(with: match.range(at: 1))
                let length = Int(ns.substring(with: match.range(at: 2))) ?? 0
                let body = ns.substring(with: match.range(at: 3))
                let tail = ns.substring(with: match.range(at: 4))
                guard !protectedGlobals.contains(name), isStringSection(tail, expected: "__TEXT,__ustring"),
                      length <= 4096, encryptedUnits + length <= 65_536,
                      let raw = parseWords(body), raw.count == length else { continue }
                let encryptedLength = raw.last == 0 ? length - 1 : length
                guard encryptedLength >= 2 else { continue }
                encryptedUnits += length
                let keyLength = max(2, min(8, encryptedLength))
                let key = normalizedKey(randomBytes(keyLength * 2), count: keyLength * 2)
                entries.append(Entry(
                    original: name,
                    name: nextName(),
                    length: length,
                    encryptedLength: encryptedLength,
                    payload: .words(raw),
                    key: key,
                    keyName: nextName(),
                ))
            }
        }

        guard !entries.isEmpty else { return Report(text: text, strings: 0) }
        if lines.contains(where: {
            $0.hasPrefix("module asm") || $0.range(of: #"\b(?:call|callbr|invoke)\b.*\basm\b"#, options: .regularExpression) != nil
        }) {
            return Report(text: text, strings: 0, failure: "模块含汇编，无法核对字符串地址是否在解密前使用")
        }
        let byOriginal = Dictionary(uniqueKeysWithValues: entries.map { ($0.original, $0) })
        var output: [String] = []
        output.reserveCapacity(lines.count + entries.count * 12)
        for line in lines {
            var rewritten = line
            let declarationName = line.first == "@"
                ? line.firstIndex(of: "=").map { String(line[..<$0]).trimmingCharacters(in: .whitespaces) }
                : nil
            if let declarationName, let entry = byOriginal[declarationName] {
                rewritten = declaration(for: entry, originalLine: line)
            } else {
                rewritten = replaceGlobalIdentifiers(in: line, map: byOriginal.mapValues(\.name))
            }
            output.append(rewritten)
        }

        let functionName = uniqueFunctionName(in: output, base: "@__apelin_decrypt_strings")
        let stateName = uniqueFunctionName(in: output, base: "@__apelin_string_state")
        let localPrefix = uniqueFunctionName(in: output, base: "%__apelin_string.")
        guard var instrumented = injectDecryptCalls(
            into: output,
            helperName: functionName,
            encryptedNames: Set(entries.map(\.name)),
        ) else {
            return Report(text: text, strings: 0, failure: "无法安全注入函数入口解密逻辑")
        }
        instrumented = instrumented.map(stripMemoryEffects)
        instrumented.append(contentsOf: decryptFunction(
            entries,
            name: functionName,
            stateName: stateName,
            localPrefix: localPrefix,
        ))
        instrumented.append("\(stateName) = internal global i8 0, align 1")
        var result = instrumented.joined(separator: "\n")
        if !result.hasSuffix("\n") { result.append("\n") }
        return Report(text: result, strings: entries.count)
    }

    private static func protectedGlobalNames(in lines: [String]) -> Set<String> {
        var protected: Set<String> = []
        var inFunction = false
        var functionGlobals: Set<String> = []
        var hasLogging = false
        for line in lines {
            if line.hasPrefix("define ") {
                inFunction = true
                functionGlobals.removeAll()
                hasLogging = false
                continue
            }
            if line == "}" {
                if hasLogging { protected.formUnion(functionGlobals) }
                inFunction = false
                continue
            }
            if inFunction {
                functionGlobals.formUnion(globalIdentifiers(in: line))
                if line.contains("@_os_log_") || line.contains("@_os_signpost_")
                    || line.contains("@llvm.oslog") || line.contains("$s2os0A4_log") {
                    hasLogging = true
                }
                continue
            }
            if line.first == "@", let equal = line.firstIndex(of: "=") {
                let lhs = String(line[..<equal]).trimmingCharacters(in: .whitespaces)
                let rhs = String(line[line.index(after: equal)...])
                let sensitive = ["__objc_", "__swift5_", "__constg_swiftt", "llvm.metadata", "__TEXT,__const"]
                    .contains(where: line.contains)
                    || line.contains("ptrtoint")
                    || lhs.hasPrefix("@_ZTI") || lhs.hasPrefix("@\"_ZTI")
                    || lhs.contains("__block_descriptor_")
                // 全局初始化器／别名可能把地址暴露给模块外或更早的运行时读取。
                protected.formUnion(globalIdentifiers(in: rhs))
                if sensitive { protected.insert(lhs) }
            }
        }
        if hasLogging { protected.formUnion(functionGlobals) }
        return protected
    }

    private static func isGlobalNameCharacter(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 45, 46, 36, 95, 48...57, 65...90, 97...122: return true
        default: return false
        }
    }

    private static func globalIdentifiers(in line: String) -> [String] {
        let scalars = Array(line.unicodeScalars)
        var names: [String] = []
        var index = 0
        var inString = false
        var escaped = false
        while index < scalars.count {
            let scalar = scalars[index]
            if inString {
                if scalar == "\\" && !escaped { escaped = true }
                else {
                    if scalar == "\"" && !escaped { inString = false }
                    escaped = false
                }
                index += 1
                continue
            }
            if scalar == ";" { break }
            if scalar == "\"" { inString = true; index += 1; continue }
            guard scalar == "@" else { index += 1; continue }
            let start = index
            index += 1
            if index < scalars.count, scalars[index] == "\"" {
                index += 1
                var quotedEscape = false
                while index < scalars.count {
                    if scalars[index] == "\"" && !quotedEscape { index += 1; break }
                    if scalars[index] == "\\" && !quotedEscape { quotedEscape = true }
                    else { quotedEscape = false }
                    index += 1
                }
            } else {
                while index < scalars.count, isGlobalNameCharacter(scalars[index]) { index += 1 }
            }
            if index > start + 1 {
                names.append(String(String.UnicodeScalarView(scalars[start..<index])))
            }
        }
        return names
    }

    private static func replaceGlobalIdentifiers(in line: String, map: [String: String]) -> String {
        guard !map.isEmpty else { return line }
        let scalars = Array(line.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        var index = 0
        var inString = false
        var escaped = false
        while index < scalars.count {
            let scalar = scalars[index]
            if inString {
                out.append(scalar)
                if scalar == "\\" && !escaped { escaped = true }
                else {
                    if scalar == "\"" && !escaped { inString = false }
                    escaped = false
                }
                index += 1
                continue
            }
            if scalar == ";" {
                out.append(contentsOf: scalars[index...])
                break
            }
            if scalar == "\"" {
                inString = true
                out.append(scalar)
                index += 1
                continue
            }
            guard scalar == "@" else { out.append(scalar); index += 1; continue }
            let start = index
            index += 1
            if index < scalars.count, scalars[index] == "\"" {
                index += 1
                var quotedEscape = false
                while index < scalars.count {
                    if scalars[index] == "\"" && !quotedEscape { index += 1; break }
                    if scalars[index] == "\\" && !quotedEscape { quotedEscape = true }
                    else { quotedEscape = false }
                    index += 1
                }
            } else {
                while index < scalars.count, isGlobalNameCharacter(scalars[index]) { index += 1 }
            }
            let token = String(String.UnicodeScalarView(scalars[start..<index]))
            out.append(contentsOf: (map[token] ?? token).unicodeScalars)
        }
        return String(out)
    }

    private static func injectDecryptCalls(
        into lines: [String],
        helperName: String,
        encryptedNames: Set<String>,
    ) -> [String]? {
        var groups: [String: String] = [:]
        for line in lines where line.hasPrefix("attributes #") {
            let parts = line.split(separator: " ", maxSplits: 2)
            if parts.count == 3 { groups[String(parts[1])] = String(parts[2]) }
        }

        var output: [String] = []
        output.reserveCapacity(lines.count + lines.count / 4)
        var index = 0
        var instrumentedFunctions = 0
        while index < lines.count {
            guard lines[index].hasPrefix("define ") else {
                output.append(lines[index])
                index += 1
                continue
            }
            let start = index
            var headerEnd = index
            while headerEnd < lines.count, !lines[headerEnd].trimmingCharacters(in: .whitespaces).hasSuffix("{") {
                headerEnd += 1
            }
            guard headerEnd < lines.count else { return nil }
            var end = headerEnd + 1
            while end < lines.count, lines[end] != "}" { end += 1 }
            guard end < lines.count else { return nil }

            let header = lines[start...headerEnd].joined(separator: " ")
            let body = Array(lines[(headerEnd + 1) ..< end])
            let references = Set(body.flatMap(globalIdentifiers(in:)))
            let mentionsEncrypted = !references.isDisjoint(with: encryptedNames)
            let attributeTokens = header.split(whereSeparator: { $0 == " " || $0 == "\t" }).filter { $0.hasPrefix("#") }
            let hasNaked = header.contains(" naked") || attributeTokens.contains { token in
                groups[String(token)]?.contains("naked") == true
            }
            if hasNaked {
                if mentionsEncrypted { return nil }
                output.append(contentsOf: lines[start...end])
                index = end + 1
                continue
            }

            output.append(contentsOf: lines[start ... headerEnd])
            let firstBodyLine = (headerEnd + 1 ..< end).first { line in
                let value = lines[line].trimmingCharacters(in: .whitespaces)
                return !value.isEmpty && !value.hasPrefix(";")
            } ?? end
            let hasEntryLabel = firstBodyLine < end
                && lines[firstBodyLine].trimmingCharacters(in: .whitespaces).range(
                    of: #"^(?:[-A-Za-z$._0-9]+|\"(?:\\.|[^\"])*\"):\s*(?:;.*)?$"#,
                    options: .regularExpression,
                ) != nil
            if hasEntryLabel {
                output.append(contentsOf: lines[(headerEnd + 1) ... firstBodyLine])
                output.append("  call void \(helperName)()")
                output.append(contentsOf: lines[(firstBodyLine + 1) ..< end])
            } else {
                output.append("  call void \(helperName)()")
                output.append(contentsOf: lines[(headerEnd + 1) ..< end])
            }
            output.append("}")
            instrumentedFunctions += 1
            index = end + 1
        }
        return instrumentedFunctions > 0 ? output : nil
    }

    /// 写全局的解密调用不能留在承诺不读写内存或不进行同步的函数中。
    /// 只移除优化承诺，不把全局名、SSA 名和字符串误当成属性。
    private static func stripMemoryEffects(_ line: String) -> String {
        guard !line.trimmingCharacters(in: .whitespaces).hasPrefix(";") else { return line }
        let pattern = #"\"(?:\\.|[^\"\\])*\"|(?<![-A-Za-z0-9_.$@%])(?:memory\([^)]*\)|readnone|readonly|argmemonly|inaccessiblememonly|inaccessiblemem_or_argmemonly|speculatable|nosync)(?![-A-Za-z0-9_.$@%])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return line }
        let ns = line as NSString
        var result = line
        for match in regex.matches(in: line, range: NSRange(location: 0, length: ns.length)).reversed() {
            let token = ns.substring(with: match.range)
            guard !token.hasPrefix("\"") else { continue }
            if let range = Range(match.range, in: result) { result.removeSubrange(range) }
        }
        return result
    }

    private static func isStringSection(_ tail: String, expected: String) -> Bool {
        guard let range = tail.range(of: #"section\s+\"([^\"]+)\""#, options: .regularExpression) else {
            // Clang 的普通 C 字符串通常不显式携带 section；链接器按常量类型选择节。
            // 有 section 关键字却无法解析时仍拒绝，不能误当默认布局。
            return !tail.contains("section")
        }
        let section = String(tail[range]).replacingOccurrences(of: "section", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        return section == expected || section.hasPrefix(expected + ",")
    }

    private static func parseBytes(_ body: String) -> [UInt8]? {
        var result: [UInt8] = []
        let scalars = Array(body.unicodeScalars)
        var index = 0
        while index < scalars.count {
            if scalars[index] == "\\" {
                guard index + 1 < scalars.count else { return nil }
                if index + 2 < scalars.count,
                   let high = hex(scalars[index + 1]), let low = hex(scalars[index + 2]) {
                    result.append((high << 4) | low)
                    index += 3
                } else {
                    let value: UInt8
                    switch scalars[index + 1] {
                    case "n": value = 10
                    case "r": value = 13
                    case "t": value = 9
                    case "\\": value = 92
                    case "\"": value = 34
                    default: return nil
                    }
                    result.append(value)
                    index += 2
                }
            } else {
                result.append(contentsOf: String(scalars[index]).utf8)
                index += 1
            }
        }
        return result
    }

    private static func parseWords(_ body: String) -> [UInt16]? {
        let tokens = body.split { $0 == "," || $0 == " " || $0 == "\t" || $0 == "\n" }
        var result: [UInt16] = []
        for token in tokens where token.hasPrefix("i16") == false {
            let value: UInt16?
            if token.hasPrefix("0x") || token.hasPrefix("0X") {
                value = UInt16(token.dropFirst(2), radix: 16)
            } else {
                value = UInt16(token)
            }
            guard let value else { return nil }
            result.append(value)
        }
        return result
    }

    private static func hex(_ scalar: UnicodeScalar) -> UInt8? {
        switch scalar.value {
        case 48...57: return UInt8(scalar.value - 48)
        case 65...70: return UInt8(scalar.value - 55)
        case 97...102: return UInt8(scalar.value - 87)
        default: return nil
        }
    }

    private static func normalizedKey(_ bytes: [UInt8], count: Int) -> [UInt8] {
        if bytes.count >= count { return Array(bytes.prefix(count)).map { $0 == 0 ? 0xA5 : $0 } }
        var output = bytes.map { $0 == 0 ? 0xA5 : $0 }
        while output.count < count { output.append(UInt8((output.count * 37 + 91) & 0xFF)) }
        return output
    }

    private static func declaration(for entry: Entry, originalLine: String) -> String {
        let suffix = sourceSuffix(originalLine)
            .replacingOccurrences(of: #",\s*section\s+\"[^\"]+\""#, with: "", options: .regularExpression)
        switch entry.payload {
        case let .bytes(raw):
            var encrypted = raw
            for index in 0 ..< entry.encryptedLength { encrypted[index] ^= entry.key[index % entry.key.count] }
            return "\(entry.name) = private global [\(entry.length) x i8] c\"\(formatBytes(encrypted))\"\(suffix)"
        case let .words(raw):
            var encrypted = raw
            let key = keyWords(entry.key)
            for index in 0 ..< entry.encryptedLength { encrypted[index] ^= key[index % key.count] }
            let values = encrypted.map { "i16 \($0)" }.joined(separator: ", ")
            return "\(entry.name) = private global [\(entry.length) x i16] [\(values)]\(suffix)"
        }
    }

    private static func sourceSuffix(_ line: String) -> String {
        if let start = line.range(of: "c\"") {
            var index = start.upperBound
            var escaped = false
            while index < line.endIndex {
                let character = line[index]
                if character == "\"" && !escaped {
                    return String(line[line.index(after: index)...])
                }
                if character == "\\" && !escaped {
                    escaped = true
                } else {
                    escaped = false
                }
                index = line.index(after: index)
            }
        }
        if let close = line.lastIndex(of: "]") {
            return String(line[line.index(after: close)...])
        }
        return ""
    }

    private static func formatBytes(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "\\%02X", $0) }.joined()
    }

    private static func keyWords(_ bytes: [UInt8]) -> [UInt16] {
        stride(from: 0, to: bytes.count - 1, by: 2).map {
            (UInt16(bytes[$0]) << 8) | UInt16(bytes[$0 + 1])
        }
    }

    private static func decryptFunction(
        _ entries: [Entry],
        name: String,
        stateName: String,
        localPrefix: String,
    ) -> [String] {
        let local = String(localPrefix.dropFirst())
        var lines: [String] = []
        for entry in entries {
            switch entry.payload {
            case .bytes:
                lines.append("\(entry.keyName) = private constant [\(entry.key.count) x i8] c\"\(formatBytes(entry.key))\", align 1")
            case .words:
                let key = keyWords(entry.key)
                let values = key.map { "i16 \($0)" }.joined(separator: ", ")
                lines.append("\(entry.keyName) = private constant [\(key.count) x i16] [\(values)], align 2")
            }
        }

        lines += [
            "define internal void \(name)() noinline nounwind {",
            "entry:",
            "  %\(local)state = load atomic i8, ptr \(stateName) acquire, align 1",
            "  %\(local)ready = icmp eq i8 %\(local)state, 2",
            "  br i1 %\(local)ready, label %\(local)exit, label %\(local)claim",
            "\(local)claim:",
            "  %\(local)claimResult = cmpxchg ptr \(stateName), i8 0, i8 1 seq_cst acquire",
            "  %\(local)won = extractvalue { i8, i1 } %\(local)claimResult, 1",
            "  br i1 %\(local)won, label %\(local)decode, label %\(local)wait",
            "\(local)wait:",
            "  %\(local)current = load atomic i8, ptr \(stateName) acquire, align 1",
            "  %\(local)done = icmp eq i8 %\(local)current, 2",
            "  br i1 %\(local)done, label %\(local)exit, label %\(local)wait",
            "\(local)decode:",
        ]

        for (entryIndex, entry) in entries.enumerated() {
            let loop = "\(local)loop.\(entryIndex)"
            let body = "\(local)body.\(entryIndex)"
            let done = "\(local)done.\(entryIndex)"
            let previous = entryIndex == 0 ? "\(local)decode" : "\(local)done.\(entryIndex - 1)"
            lines.append("  br label %\(loop)")
            switch entry.payload {
            case .bytes:
                lines += [
                    "\(loop):",
                    "  %\(local)i.\(entryIndex) = phi i64 [ 0, %\(previous) ], [ %\(local)next.\(entryIndex), %\(body) ]",
                    "  %\(local)cmp.\(entryIndex) = icmp ult i64 %\(local)i.\(entryIndex), \(entry.encryptedLength)",
                    "  br i1 %\(local)cmp.\(entryIndex), label %\(body), label %\(done)",
                    "\(body):",
                    "  %\(local)rem.\(entryIndex) = urem i64 %\(local)i.\(entryIndex), \(entry.key.count)",
                    "  %\(local)kp.\(entryIndex) = getelementptr inbounds [\(entry.key.count) x i8], ptr \(entry.keyName), i64 0, i64 %\(local)rem.\(entryIndex)",
                    "  %\(local)kv.\(entryIndex) = load i8, ptr %\(local)kp.\(entryIndex), align 1",
                    "  %\(local)sp.\(entryIndex) = getelementptr inbounds [\(entry.length) x i8], ptr \(entry.name), i64 0, i64 %\(local)i.\(entryIndex)",
                    "  %\(local)sv.\(entryIndex) = load volatile i8, ptr %\(local)sp.\(entryIndex), align 1",
                    "  %\(local)dec.\(entryIndex) = xor i8 %\(local)sv.\(entryIndex), %\(local)kv.\(entryIndex)",
                    "  store volatile i8 %\(local)dec.\(entryIndex), ptr %\(local)sp.\(entryIndex), align 1",
                    "  %\(local)next.\(entryIndex) = add nuw nsw i64 %\(local)i.\(entryIndex), 1",
                    "  br label %\(loop)",
                    "\(done):",
                ]
            case .words:
                let keyCount = keyWords(entry.key).count
                lines += [
                    "\(loop):",
                    "  %\(local)i.\(entryIndex) = phi i64 [ 0, %\(previous) ], [ %\(local)next.\(entryIndex), %\(body) ]",
                    "  %\(local)cmp.\(entryIndex) = icmp ult i64 %\(local)i.\(entryIndex), \(entry.encryptedLength)",
                    "  br i1 %\(local)cmp.\(entryIndex), label %\(body), label %\(done)",
                    "\(body):",
                    "  %\(local)rem.\(entryIndex) = urem i64 %\(local)i.\(entryIndex), \(keyCount)",
                    "  %\(local)kp.\(entryIndex) = getelementptr inbounds [\(keyCount) x i16], ptr \(entry.keyName), i64 0, i64 %\(local)rem.\(entryIndex)",
                    "  %\(local)kv.\(entryIndex) = load i16, ptr %\(local)kp.\(entryIndex), align 2",
                    "  %\(local)sp.\(entryIndex) = getelementptr inbounds [\(entry.length) x i16], ptr \(entry.name), i64 0, i64 %\(local)i.\(entryIndex)",
                    "  %\(local)sv.\(entryIndex) = load volatile i16, ptr %\(local)sp.\(entryIndex), align 2",
                    "  %\(local)dec.\(entryIndex) = xor i16 %\(local)sv.\(entryIndex), %\(local)kv.\(entryIndex)",
                    "  store volatile i16 %\(local)dec.\(entryIndex), ptr %\(local)sp.\(entryIndex), align 2",
                    "  %\(local)next.\(entryIndex) = add nuw nsw i64 %\(local)i.\(entryIndex), 1",
                    "  br label %\(loop)",
                    "\(done):",
                ]
            }
        }
        lines += [
            "  store atomic i8 2, ptr \(stateName) release, align 1",
            "  br label %\(local)exit",
            "\(local)exit:",
            "  ret void",
            "}",
        ]
        return lines
    }

    private static func uniqueFunctionName(in lines: [String], base: String) -> String {
        var candidate = base
        var serial = 0
        while lines.contains(where: { $0.contains(candidate) }) {
            serial += 1
            candidate = "\(base)_\(serial)"
        }
        return candidate
    }


    private static func defaultRandomBytes(_ count: Int) -> [UInt8] {
        (0 ..< max(1, count)).map { _ in UInt8.random(in: 1 ... 255) }
    }
}
