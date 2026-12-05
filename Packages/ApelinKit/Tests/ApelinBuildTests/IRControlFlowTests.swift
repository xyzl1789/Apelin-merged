@testable import ApelinBuild
import ApelinProject
import Foundation
import XCTest

/// 直接测试生产改写器；这些 Swift 测试须在统一验收的 Xcode 环境执行。
final class IRControlFlowTests: XCTestCase {
    private let all = ObfuscationIRControlFlow.Options(bogusControlFlow: true, instructionSubstitution: true)
    private let branches = ObfuscationIRControlFlow.Options(bogusControlFlow: true)
    private let arithmetic = ObfuscationIRControlFlow.Options(instructionSubstitution: true)

    private static let joining = """
    define i32 @f(i1 %c, i32 %a, i32 %b) {
    entry:
      br i1 %c, label %left, label %right
    left:
      %sum = add i32 %a, %b
      br label %join
    right:
      %diff = sub i32 %a, %b
      br label %join
    join:
      %p = phi i32 [ %sum, %left ], [ %diff, %right ]
      %x = xor i32 %p, 7
      ret i32 %x
    }
    """

    private func rewrite(_ text: String, _ options: ObfuscationIRControlFlow.Options, _ seed: Int) -> ObfuscationIRControlFlow.Report {
        ObfuscationIRControlFlow.rewrite(text, options: options, seed: Array(repeating: UInt8(seed), count: 8))
    }

    func testDefaultAndSameSeedAreStable() {
        XCTAssertEqual(rewrite(Self.joining, .init(), 1).text, Self.joining)
        XCTAssertFalse(rewrite(Self.joining, .init(), 1).changed)
        XCTAssertEqual(rewrite(Self.joining, all, 8).text, rewrite(Self.joining, all, 8).text)
        XCTAssertFalse(BasicProtection.rewritesIR(nil))
        XCTAssertFalse(BasicProtection.rewritesIR(.init(bogusControlFlow: false, instructionSubstitution: false)))
        XCTAssertEqual(BasicProtection.irRecompileFlags(nil), [])
        for options in [ProjectDocument.Obfuscation(bogusControlFlow: true), .init(instructionSubstitution: true)] {
            XCTAssertTrue(options.isActive)
            XCTAssertTrue(BasicProtection.rewritesIR(options))
            XCTAssertEqual(BasicProtection.irRecompileFlags(options), ["-Xclang", "-disable-llvm-passes"])
            XCTAssertNotEqual(BasicProtection.cacheValue(nil), BasicProtection.cacheValue(options))
        }
    }

    func testEveryAddedEdgeHasItsOwnPhiEntryAndNoNameCollision() throws {
        let text = "@apelin.obf.0.state = private global i32 7\n" + Self.joining
        var changed = 0
        for seed in 0 ..< 64 {
            let report = rewrite(text, branches, seed)
            guard report.changed else { continue }
            changed += 1
            XCTAssertEqual(report.substitutions, 0)
            XCTAssertTrue(report.text.contains("@apelin.obf.1.state = private global"))
            let lines = report.text.components(separatedBy: "\n")
            let phi = try XCTUnwrap(lines.first { $0.contains("= phi ") })
            let edges = lines.filter { $0.hasPrefix("apelin.obf.1.edge.") && $0.hasSuffix(":") }
            XCTAssertEqual(edges.count, report.opaqueBranches)
            for edge in edges { XCTAssertTrue(phi.contains("%" + String(edge.dropLast())), report.text) }
            XCTAssertTrue(report.text.contains("@apelin.obf.0.state = private global i32 7"))
        }
        XCTAssertGreaterThan(changed, 0)
    }

    func testUnknownPhiLeavesTheWholeEdgeAlone() {
        let aggregate = Self.joining.replacingOccurrences(of: "%p = phi i32 [ %sum, %left ], [ %diff, %right ]",
            with: "%p = phi [2 x i32] [ [i32 1, i32 2], %left ], [ [i32 3, i32 4], %right ]")
        for seed in 0 ..< 64 {
            XCTAssertEqual(rewrite(aggregate, branches, seed).text, aggregate)
            XCTAssertFalse(rewrite(aggregate, branches, seed).changed)
        }
        let mixed = Self.joining.replacingOccurrences(of: "  %x = xor i32 %p, 7",
            with: "  %tuple = phi [2 x i32] [ [i32 1, i32 2], %left ], [ [i32 3, i32 4], %right ]\n  %x = xor i32 %p, 7")
        for seed in 0 ..< 64 {
            // 第一个 PHI 可识别而第二个不可识别时，不得留下第一个的部分补边。
            XCTAssertEqual(rewrite(mixed, branches, seed).text, mixed)
        }
        // 多行 PHI 不得改一半后继续构建。
        let multiline = Self.joining.replacingOccurrences(of: "[ %sum, %left ], [ %diff, %right ]",
                                                         with: "[ %sum, %left ],\n    [ %diff, %right ]")
        for seed in 0 ..< 64 { XCTAssertEqual(rewrite(multiline, branches, seed).text, multiline) }
    }

    func testSpecialFunctionsAndReferencedNakedAttributeAreNotTouched() {
        let functions = [
            Self.joining.replacingOccurrences(of: "{\nentry:", with: "#9 {\nentry:") + "\nattributes #9 = { naked }\n",
            Self.joining.replacingOccurrences(of: "%sum = add i32 %a, %b", with: "%sum = call i32 asm \"\", \"=r\"()"),
            Self.joining.replacingOccurrences(of: "%sum = add i32 %a, %b", with: "%sum = call i32 @llvm.coro.id()"),
            Self.joining.replacingOccurrences(of: "%sum = add i32 %a, %b", with: "%sum = invoke i32 @g() to label %join unwind label %right"),
            Self.joining.replacingOccurrences(of: "%sum = add i32 %a, %b", with: "%sum = musttail call i32 @g()"),
            Self.joining.replacingOccurrences(of: "br label %join", with: "indirectbr ptr %p, [label %join]"),
        ]
        for text in functions {
            for seed in 0 ..< 12 {
                let report = rewrite(text, all, seed)
                XCTAssertEqual(report.text, text)
                XCTAssertFalse(report.changed)
                XCTAssertEqual(report.skippedFunctions, 1)
            }
        }
    }

    func testVolatileReadRelaxesOnlyItsFunctionsMemoryAttributes() throws {
        let text = Self.joining.replacingOccurrences(of: "@f(i1 %c, i32 %a, i32 %b) {", with: "@readnone(i1 %c, i32 %a, i32 %b) #0 {")
            + "\ndeclare i32 @untouched() #0\nattributes #0 = { nounwind memory(none) readnone speculatable nosync \"tag\"=\"readonly\" }\n"
        let report = try XCTUnwrap((0 ..< 64).map { rewrite(text, branches, $0) }.first { $0.changed })
        XCTAssertTrue(report.text.contains("@readnone(i1 %c, i32 %a, i32 %b) #1 {"), report.text)
        XCTAssertTrue(report.text.contains("declare i32 @untouched() #0"), report.text)
        XCTAssertTrue(report.text.contains("attributes #0 = { nounwind memory(none) readnone speculatable nosync"))
        let cloned = try XCTUnwrap(report.text.components(separatedBy: "\n").first { $0.hasPrefix("attributes #1 =") })
        XCTAssertFalse(cloned.contains("memory(none)"))
        XCTAssertFalse(cloned.contains("readnone"))
        XCTAssertFalse(cloned.contains("speculatable"))
        XCTAssertFalse(cloned.contains("nosync"))
        XCTAssertTrue(cloned.contains("\"tag\"=\"readonly\""), cloned)
    }

    func testFlagsVectorMetadataAndPoisonAreNotGuessed() {
        for instruction in ["add nsw i32 %a, %b", "add nuw i32 %a, %b", "add i32 %a, poison",
                            "add i32 %a, undef", "add <2 x i32> %a, %b", "add i32 %a, %b, !dbg !0"] {
            let text = "define i32 @g(i32 %a, i32 %b) {\nentry:\n  %r = \(instruction)\n  ret i32 %r\n}\n"
            for seed in 0 ..< 32 { XCTAssertEqual(rewrite(text, arithmetic, seed).text, text) }
        }
    }

    /// 解释生产改写器输出的直线整数 IR；不拿另一份变换器代替被测实现。
    func testActualSubstitutionsPreserveScalarArithmetic() throws {
        for width in [8, 16, 32, 64] {
            let mask: UInt64 = width == 64 ? .max : (UInt64(1) << width) - 1
            for op in ["add", "sub", "xor", "or", "and", "mul"] {
                let rhs = op == "mul" ? "5" : "%b"
                let source = "define i\(width) @g(i\(width) %a, i\(width) %b) {\nentry:\n  %r = \(op) i\(width) %a, \(rhs)\n  ret i\(width) %r\n}\n"
                let report = try XCTUnwrap((0 ..< 64).map { rewrite(source, arithmetic, $0) }.first { $0.substitutions > 0 }, op)
                let program = try parseArithmetic(report.text)
                let values: [UInt64] = width == 8 ? Array(0 ... 255) : [0, 1, 2, 7, 127, 255, mask >> 1, mask - 1, mask]
                for a in values {
                    for b in values {
                        let expected = calculate(op, a, op == "mul" ? 5 : b) & mask
                        var state = ["%a": a, "%b": b]
                        for instruction in program {
                            let lhs = try XCTUnwrap(state[instruction.lhs] ?? UInt64(instruction.lhs))
                            let rhs = try XCTUnwrap(state[instruction.rhs] ?? UInt64(instruction.rhs))
                            state[instruction.result] = calculate(instruction.op, lhs, rhs) & mask
                        }
                        XCTAssertEqual(state["%r"], expected, "i\(width) \(op) \(a) \(b)")
                    }
                }
            }
        }
    }

    private struct Instruction { var result: String; var op: String; var lhs: String; var rhs: String }
    private func parseArithmetic(_ text: String) throws -> [Instruction] {
        let regex = try NSRegularExpression(pattern: #"^\s*(%[^ ]+) = (add|sub|xor|or|and|mul|shl) i\d+ ([^, ]+), ([^, ]+)$"#)
        return text.components(separatedBy: "\n").compactMap { line in
            let ns = line as NSString
            guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
            return Instruction(result: ns.substring(with: match.range(at: 1)), op: ns.substring(with: match.range(at: 2)),
                               lhs: ns.substring(with: match.range(at: 3)), rhs: ns.substring(with: match.range(at: 4)))
        }
    }
    private func calculate(_ op: String, _ a: UInt64, _ b: UInt64) -> UInt64 {
        switch op {
        case "add": return a &+ b
        case "sub": return a &- b
        case "xor": return a ^ b
        case "or": return a | b
        case "and": return a & b
        case "mul": return a &* b
        case "shl": return a &<< b
        default: XCTFail("未知整数指令：\(op)"); return 0
        }
    }
}
