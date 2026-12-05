import Foundation

/// 从 Luros 的映射头方案接入；仅发现明确的项目实现，不把正则猜测当作 ABI 证明。
/// 一个项目共用一张表；词法不完整时拒绝，不忽略排除信息。原文件不被改写。
enum ObjCAutoRename {
    enum Role: Equatable { case implementation, header, otherSource, metadata }
    struct Input {
        var path: String
        var data: Data
        var role: Role
    }
    struct Analysis {
        var classes: Set<String> = []
        var protocols: Set<String> = []
        var selectors: Set<String> = []
        var occupied: Set<String> = []
        var protected: Set<String> = []
        var candidates: Set<String> { classes.union(protocols).union(selectors) }
    }
    struct Mapping {
        var classes: [String: String]
        var protocols: [String: String]
        var selectors: [String: String]
        var all: [String: String]
        var header: String {
            let lines = all.sorted { $0.key < $1.key }.map { "#define \($0.key) \($0.value)" }
            return "#ifndef APELIN_AUTO_OBJC_MAP_H\n#define APELIN_AUTO_OBJC_MAP_H\n#ifndef __OBJC__\n#error 此映射仅用于 Objective-C 编译\n#endif\n"
                + lines.joined(separator: "\n") + "\n#endif\n"
        }
    }
    struct Refused: Error, CustomStringConvertible {
        var description: String
    }
    private struct Token {
        enum Kind: Equatable { case word, symbol, literal }
        var kind: Kind
        var text: String
    }
    private struct Scope {
        var kind: String
        var name: String
        var category: Bool
        var body: [Token]
    }

    static func identifiers(in data: Data) -> Set<String> {
        let bytes = Array(data)
        var out: Set<String> = []
        var i = 0
        while i < bytes.count {
            if isStart(bytes[i]) {
                let start = i
                repeat { i += 1 } while i < bytes.count && isContinue(bytes[i])
                out.insert(String(decoding: bytes[start ..< i], as: UTF8.self))
            } else { i += 1 }
        }
        return out
    }

    static func analyze(_ inputs: [Input], excludes: [String], hasSwift: Bool) throws -> Analysis {
        var out = Analysis()
        var scopes: [Scope] = []
        for name in excludes { out.protected.formUnion(identifiers(in: Data(name.utf8))) }
        out.protected.formUnion(defaultProtected)
        for input in inputs {
            out.occupied.formUnion(identifiers(in: input.data))
            if input.role == .metadata {
                out.protected.formUnion(identifiers(in: input.data))
                continue
            }
            if input.role == .otherSource {
                out.protected.formUnion(identifiers(in: input.data))
                let ext = (input.path as NSString).pathExtension.lowercased()
                if ext == "swift" || ext == "modulemap" { continue }
            }
            guard let text = String(data: input.data, encoding: .utf8), !input.data.contains(0) else {
                throw Refused(description: "自动改名只扫描不含 NUL 的 UTF-8 源码：\(input.path)")
            }
            let tokens = try lex(text, path: input.path, protected: &out.protected)
            if hasSwift && input.role == .header {
                // 桥接可以跨多层头文件或模块；保守保护全部项目头，不只追一层 include。
                out.protected.formUnion(identifiers(in: input.data))
            }
            let found = try collectScopes(tokens, path: input.path)
            scopes += found
            if input.role == .implementation {
                out.classes.formUnion(found.filter { $0.kind == "implementation" && !$0.category }.map(\.name))
            }
            collectProperties(tokens, into: &out.protected)
        }
        // 同名类和协议最终必须使用同一个宏值，不能生成两个相互覆盖的 define。
        for scope in scopes {
            if scope.kind == "protocol" { out.protocols.insert(scope.name) }
            if scope.category && !out.classes.contains(scope.name) {
                out.protected.formUnion(scope.body.filter { $0.kind == .word }.map(\.text))
            }
        }
        // 单有协议声明不能证明其由项目拥有：只收集项目实现类明确采用的协议及其本地父协议。
        var adopted: Set<String> = []
        var previous = -1
        while adopted.count != previous {
            previous = adopted.count
            for scope in scopes where out.classes.contains(scope.name) || (scope.kind == "protocol" && adopted.contains(scope.name)) {
                var angle = 0
                for token in scope.body {
                    if token.text == "{" || token.text == "-" || token.text == "+" || token.text == "@" { break }
                    if token.text == "<" { angle += 1 }
                    if token.text == ">" { angle -= 1 }
                    if angle > 0 && token.kind == .word { adopted.insert(token.text) }
                }
            }
        }
        out.protocols.formIntersection(adopted)
        for scope in scopes {
            let methods = methodParts(scope.body)
            if out.classes.contains(scope.name) || (scope.kind == "protocol" && out.protocols.contains(scope.name)) {
                out.selectors.formUnion(methods)
            } else {
                // 私有系统声明与外部协议的方法同样不能被全局宏间接改名。
                out.protected.formUnion(methods)
                out.protected.insert(scope.name)
            }
        }
        out.selectors = Set(out.selectors.filter(safeSelector))
        out.classes = Set(out.classes.filter(safeType))
        out.protocols = Set(out.protocols.filter(safeType))
        return out
    }

    static func makeMap(_ analysis: Analysis, nonce: String = UUID().uuidString) -> Mapping {
        let available = analysis.candidates.subtracting(analysis.protected).sorted()
        let salt = nonce.utf8.filter { (48 ... 57).contains($0) || (65 ... 90).contains($0) || (97 ... 122).contains($0) }
        let prefix = "_xyzl_" + String(decoding: salt.prefix(32), as: UTF8.self) + "_"
        var occupied = analysis.occupied.union(analysis.protected)
        var all: [String: String] = [:]
        var counter = 0
        for original in available {
            var replacement: String
            repeat {
                replacement = prefix + String(counter, radix: 16)
                counter += 1
            } while !occupied.insert(replacement).inserted
            all[original] = replacement
        }
        return Mapping(classes: all.filter { analysis.classes.contains($0.key) },
                       protocols: all.filter { analysis.protocols.contains($0.key) },
                       selectors: all.filter { analysis.selectors.contains($0.key) }, all: all)
    }

    private static func isStart(_ byte: UInt8) -> Bool {
        (65 ... 90).contains(byte) || (97 ... 122).contains(byte) || byte == 95
    }
    private static func isContinue(_ byte: UInt8) -> Bool { isStart(byte) || (48 ... 57).contains(byte) }
    private static func safeType(_ name: String) -> Bool {
        !name.hasPrefix("_") && !["NS", "UI", "CF", "CA", "WK", "PS"].contains(where: name.hasPrefix)
    }
    private static func safeSelector(_ name: String) -> Bool {
        guard name.utf8.count >= 8, !name.hasPrefix("_"), name.contains(where: { $0.isUppercase || $0 == "_" }) else { return false }
        // ARC 方法族与 KVC／生命周期前缀不按长度放行，否则可能改变所有权或动态派发。
        return !["init", "alloc", "new", "copy", "mutableCopy", "set", "get", "is", "view", "load",
                 "tableView", "collectionView", "application", "scene", "gesture", "accessibility",
                 "observeValue", "resolve", "forward", "responds", "conforms"].contains(where: name.hasPrefix)
    }

    /// C 预处理的续行先拼接，避免注释续行或拆开的名称误入候选集。
    private static func lex(_ source: String, path: String, protected: inout Set<String>) throws -> [Token] {
        let text = source.replacingOccurrences(of: "\\\r\n", with: "").replacingOccurrences(of: "\\\n", with: "")
        let bytes = Array(text.utf8)
        var out: [Token] = []
        var i = 0
        var lineStart = true
        let rawPrefixes = ["R\"", "u8R\"", "uR\"", "UR\"", "LR\""].map { Array($0.utf8) }
        func fail(_ reason: String) -> Refused { Refused(description: "自动改名无法完整扫描 \(path)：\(reason)") }
        while i < bytes.count {
            let b = bytes[i]
            if b == 10 { lineStart = true; i += 1; continue }
            if b == 32 || b == 9 || b == 13 { i += 1; continue }
            if b == 47, i + 1 < bytes.count, bytes[i + 1] == 47 {
                while i < bytes.count && bytes[i] != 10 { i += 1 }
                continue
            }
            if b == 47, i + 1 < bytes.count, bytes[i + 1] == 42 {
                i += 2
                var closed = false
                while i + 1 < bytes.count {
                    if bytes[i] == 10 { lineStart = true }
                    if bytes[i] == 42 && bytes[i + 1] == 47 { i += 2; closed = true; break }
                    i += 1
                }
                guard closed else { throw fail("块注释未闭合") }
                continue
            }
            if lineStart && b == 35 {
                let start = i
                while i < bytes.count && bytes[i] != 10 { i += 1 }
                let directive = Data(bytes[start ..< i])
                let directiveText = String(decoding: directive, as: UTF8.self)
                let head = directiveText.dropFirst().trimmingCharacters(in: .whitespaces).prefix(while: { $0.isLetter || $0 == "_" })
                if directiveText.contains("/*") && !directiveText.contains("*/") { throw fail("预处理指令含跨行块注释，须先整理源码") }
                // include 的文件名不是运行时字符串；其余指令全部保护，含宏和字符串化。
                if head == "include" || head == "import" {
                    let argument = directiveText.dropFirst().trimmingCharacters(in: .whitespaces).dropFirst(head.count)
                        .trimmingCharacters(in: .whitespaces)
                    guard let opener = argument.first, opener == "\"" || opener == "<",
                          let closing = argument.dropFirst().firstIndex(of: opener == "\"" ? "\"" : ">") else {
                        throw fail("宏生成的 include／import 不能证明扫描范围完整")
                    }
                    let header = String(argument[argument.index(after: argument.startIndex) ..< closing])
                    let parts = header.split(separator: "/", omittingEmptySubsequences: false)
                    let ext = (header as NSString).pathExtension.lowercased()
                    guard !header.contains("\\"), !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                          opener == "<" || ["h", "hh", "hpp", "hxx", "inc", "def", "inl", "ipp"].contains(ext) else {
                        throw fail("include／import 使用了未扫描的绝对、越级或特殊文件名")
                    }
                } else if head == "include_next" || head == "embed" {
                    throw fail("扩展预处理导入须手工处理，不能保证排除集完整")
                } else {
                    if head.isEmpty && !directiveText.dropFirst().trimmingCharacters(in: .whitespaces).isEmpty {
                        throw fail("无法识别的预处理指令")
                    }
                    protected.formUnion(identifiers(in: directive))
                    let body = try lex(String(directiveText.dropFirst()), path: path, protected: &protected)
                    if body.contains(where: { $0.kind == .symbol && $0.text == "#" }) {
                        throw fail("字符串化或 token 拼接宏须手工处理，不能保证自动映射一致")
                    }
                }
                continue
            }
            lineStart = false
            // Objective-C++ 原始字面量可以包含引号、注释和假的 @implementation。
            if let prefix = rawPrefixes.first(where: { bytes[i...].starts(with: $0) }) {
                let start = i + prefix.count
                var opening = start
                while opening < bytes.count && bytes[opening] != 40 && opening - start <= 16 { opening += 1 }
                guard opening < bytes.count, bytes[opening] == 40, opening - start <= 16 else { throw fail("原始字面量分隔符无效") }
                let delimiter = Array(bytes[start ..< opening])
                guard delimiter.allSatisfy({ $0 > 32 && $0 != 41 && $0 != 92 }) else { throw fail("原始字面量分隔符无效") }
                let ending = [UInt8(41)] + delimiter + [34]
                i = opening + 1
                let body = i
                while i + ending.count <= bytes.count && Array(bytes[i ..< i + ending.count]) != ending { i += 1 }
                guard i + ending.count <= bytes.count else { throw fail("原始字面量未闭合") }
                out.append(Token(kind: .literal, text: String(decoding: bytes[body ..< i], as: UTF8.self)))
                i += ending.count
                continue
            }
            if b == 34 || b == 39 {
                let quote = b
                i += 1
                var value: [UInt8] = []
                var closed = false
                while i < bytes.count {
                    let current = bytes[i]; i += 1
                    if current == quote { closed = true; break }
                    guard current != 10 && current != 13 else { throw fail("普通字面量含未转义换行") }
                    if current != 92 { value.append(current); continue }
                    guard i < bytes.count else { throw fail("转义未闭合") }
                    let escaped = bytes[i]; i += 1
                    if (48 ... 55).contains(escaped) {
                        var number = Int(escaped - 48)
                        var count = 1
                        while i < bytes.count && count < 3 && (48 ... 55).contains(bytes[i]) {
                            number = number * 8 + Int(bytes[i] - 48); i += 1; count += 1
                        }
                        value.append(UInt8(truncatingIfNeeded: number))
                    } else if escaped == 120 || escaped == 117 || escaped == 85 {
                        let maximum = escaped == 120 ? 8 : escaped == 117 ? 4 : 8
                        var digits = ""
                        while i < bytes.count && digits.count < maximum && isHex(bytes[i]) {
                            digits.append(Character(UnicodeScalar(bytes[i]))); i += 1
                        }
                        guard !digits.isEmpty, let number = UInt32(digits, radix: 16) else { throw fail("十六进制转义无效") }
                        if escaped == 120 {
                            guard number <= 255 else { throw fail("宽十六进制转义须手工排除") }
                            value.append(UInt8(number))
                        } else {
                            guard digits.count == maximum, let scalar = UnicodeScalar(number) else { throw fail("Unicode 转义无效") }
                            value += String(scalar).utf8
                        }
                    } else {
                        let simple: [UInt8: UInt8] = [110: 10, 114: 13, 116: 9, 97: 7, 98: 8, 102: 12, 118: 11]
                        value.append(simple[escaped] ?? escaped)
                    }
                }
                guard closed else { throw fail("字面量未闭合") }
                out.append(Token(kind: .literal, text: String(decoding: value, as: UTF8.self)))
                continue
            }
            if isStart(b) {
                let start = i
                repeat { i += 1 } while i < bytes.count && isContinue(bytes[i])
                out.append(Token(kind: .word, text: String(decoding: bytes[start ..< i], as: UTF8.self)))
                continue
            }
            out.append(Token(kind: .symbol, text: String(decoding: [b], as: UTF8.self)))
            i += 1
        }
        var adjacent = ""
        for token in out {
            if token.kind == .literal {
                adjacent += token.text
                protected.formUnion(identifiers(in: Data(token.text.utf8)))
            } else if token.text != "@" && !["u8", "u", "U", "L"].contains(token.text) {
                protected.formUnion(identifiers(in: Data(adjacent.utf8)))
                adjacent = ""
            }
        }
        protected.formUnion(identifiers(in: Data(adjacent.utf8)))
        // 字面量已计入排除集；其内容不能再冒充 @end、分号或大括号。
        return out.map { $0.kind == .literal ? Token(kind: .literal, text: "") : $0 }
    }
    private static func isHex(_ b: UInt8) -> Bool {
        (48 ... 57).contains(b) || (65 ... 70).contains(b) || (97 ... 102).contains(b)
    }

    private static func collectScopes(_ tokens: [Token], path: String) throws -> [Scope] {
        var scopes: [Scope] = []
        var active: Scope?
        var i = 0
        while i < tokens.count {
            if tokens[i].text == "@", i + 1 < tokens.count {
                let kind = tokens[i + 1].text
                if kind == "end" {
                    guard let scope = active else { throw Refused(description: "自动改名遇到无起点的 @end：\(path)") }
                    scopes.append(scope); active = nil; i += 2; continue
                }
                if ["implementation", "interface", "protocol"].contains(kind) {
                    if kind == "protocol", i + 2 < tokens.count, tokens[i + 2].text == "(" {
                        active?.body += Array(tokens[i ... i + 1]); i += 2; continue
                    }
                    guard i + 2 < tokens.count, tokens[i + 2].kind == .word else {
                        throw Refused(description: "自动改名遇到宏或无法识别的声明：\(path)")
                    }
                    let name = tokens[i + 2].text
                    let after = i + 3 < tokens.count ? tokens[i + 3].text : ""
                    if kind == "protocol" && (after == ";" || after == ",") {
                        while i < tokens.count && tokens[i].text != ";" { i += 1 }
                        continue
                    }
                    guard active == nil else { throw Refused(description: "自动改名不支持条件分支交错的声明：\(path)") }
                    active = Scope(kind: kind, name: name, category: after == "(", body: [])
                    i += 3; continue
                }
            }
            active?.body.append(tokens[i]); i += 1
        }
        guard active == nil else { throw Refused(description: "自动改名遇到未闭合的声明：\(path)") }
        return scopes
    }

    private static func methodParts(_ tokens: [Token]) -> Set<String> {
        var out: Set<String> = []
        var depth = 0
        var i = 0
        while i < tokens.count {
            let text = tokens[i].text
            if text == "{" { depth += 1 }
            if text == "}" { depth -= 1 }
            guard depth == 0, (text == "-" || text == "+"), i + 1 < tokens.count, tokens[i + 1].text == "(" else { i += 1; continue }
            i += 1
            var parens = 0
            repeat {
                if tokens[i].text == "(" { parens += 1 }
                if tokens[i].text == ")" { parens -= 1 }
                i += 1
            } while i < tokens.count && parens > 0
            var signature: [Token] = []
            while i < tokens.count {
                let token = tokens[i]
                if parens == 0 && (token.text == ";" || token.text == "{") { break }
                if token.text == "(" { parens += 1 }
                if parens == 0 { signature.append(token) }
                if token.text == ")" { parens -= 1 }
                i += 1
            }
            // 未知属性或宏的签名不收集，不能把参数名误认为方法名。
            let words = signature.filter { $0.kind == .word }.map(\.text)
            if words.contains(where: { $0.hasPrefix("__") || $0 == "NS_SWIFT_NAME" }) { continue }
            if !signature.contains(where: { $0.text == ":" }) {
                if signature.count == 1, signature[0].kind == .word { out.insert(signature[0].text) }
            } else {
                for index in signature.indices where index + 1 < signature.count && signature[index].kind == .word && signature[index + 1].text == ":" {
                    out.insert(signature[index].text)
                }
            }
        }
        return out
    }

    private static func collectProperties(_ tokens: [Token], into set: inout Set<String>) {
        var i = 0
        while i + 1 < tokens.count {
            guard tokens[i].text == "@" && ["property", "synthesize", "dynamic"].contains(tokens[i + 1].text) else { i += 1; continue }
            i += 2
            while i < tokens.count && tokens[i].text != ";" {
                if tokens[i].kind == .word {
                    let name = tokens[i].text
                    set.insert(name)
                    if let first = name.first { set.insert("set" + String(first).uppercased() + name.dropFirst()) }
                    set.insert("_" + name)
                }
                i += 1
            }
        }
    }

    private static let defaultProtected: Set<String> = [
        "main", "load", "initialize", "alloc", "new", "copy", "mutableCopy", "dealloc", "retain", "release",
        "autorelease", "class", "superclass", "self", "description", "debugDescription", "hash", "isEqual",
        "copyWithZone", "mutableCopyWithZone", "respondsToSelector", "conformsToProtocol", "performSelector",
        "methodSignatureForSelector", "forwardInvocation", "doesNotRecognizeSelector", "valueForKey", "setValue",
        "supportsSecureCoding", "encodeWithCoder", "initWithCoder", "layoutSubviews", "drawRect", "sizeThatFits",
        "intrinsicContentSize", "AppDelegate", "SceneDelegate", "ViewController", "RootListController",
        "NSObject", "UIResponder", "UIViewController", "UIView", "UIApplication", "UIScene", "PSListController",
    ]
}
